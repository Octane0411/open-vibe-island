import Foundation
import Testing
@testable import OpenIslandCore

struct CodexAppServerLifecycleTests {
    @Test
    func cancelledPendingReadIgnoresLateResponse() async throws {
        let client = CodexAppServerClient()
        let pipe = Pipe()
        client.stdin = pipe.fileHandleForWriting
        defer { client.stop() }
        let task = Task { try await client.latestTurn(threadID: "pending") }
        let server = runMockServer {
            let request = try #require(JSONSerialization.jsonObject(with: pipe.fileHandleForReading.availableData) as? [String: Any])
            return try #require(request["id"] as? Int)
        }
        let id = try await server.value
        #expect(client.pendingRequestCountForTests == 1)
        task.cancel()
        do { _ = try await task.value; Issue.record("Cancelled pending read succeeded") }
        catch is CancellationError { }
        var response = try JSONSerialization.data(withJSONObject: ["id": id, "result": ["data": []]])
        response.append(10)
        client.handleIncomingData(response)
        #expect(client.pendingRequestCountForTests == 0)
    }

    @Test(arguments: [false, true])
    func optionalReadCancellationAndExpiredBudget(cancel: Bool) async throws {
        let client = CodexAppServerClient()
        let pipe = Pipe()
        client.stdin = pipe.fileHandleForWriting
        defer { client.stop() }
        if cancel {
            let task = Task { try await client.latestTurn(threadID: "cancelled") }
            task.cancel()
            do { _ = try await task.value; Issue.record("Cancelled read succeeded") }
            catch is CancellationError { }
        } else {
            do {
                _ = try await client.latestTurn(threadID: "expired", deadline: .now.advanced(by: .seconds(-1)))
                Issue.record("Expired read succeeded")
            } catch CodexAppServerError.timeout { }
        }
        #expect(client.pendingRequestCountForTests == 0)
    }

    @Test(arguments: ["modern", "legacy", "empty", "disconnect"])
    func latestTurnUsesOneSummaryWithLegacyReadFallback(scenario: String) async throws {
        let client = CodexAppServerClient()
        let pipe = Pipe()
        client.stdin = pipe.fileHandleForWriting
        client.requestTimeoutSeconds = 2
        defer {
            client.stop()
            try? pipe.fileHandleForWriting.close()
            try? pipe.fileHandleForReading.close()
        }
        let server = runMockServer {
            for index in 0..<(scenario == "legacy" ? 2 : 1) {
                let request = try #require(JSONSerialization.jsonObject(with: pipe.fileHandleForReading.availableData) as? [String: Any])
                let params = try #require(request["params"] as? [String: Any])
                #expect(params["threadId"] as? String == "attached")
                if scenario == "disconnect" { client.stop(); return }
                let id = try #require(request["id"] as? Int)
                let response: [String: Any]
                if index == 0 {
                    #expect(request["method"] as? String == "thread/turns/list")
                    #expect(params["limit"] as? Int == 1)
                    #expect(params["sortDirection"] as? String == "desc")
                    response = scenario == "legacy"
                        ? ["id": id, "error": ["code": -32601, "message": "Method not found"]]
                        : ["id": id, "result": ["data": scenario == "empty" ? [] : [["id": "B", "status": "inProgress"]]]]
                } else {
                    #expect(request["method"] as? String == "thread/read")
                    #expect(params["includeTurns"] as? Bool == true)
                    response = ["id": id, "result": ["thread": ["id": "attached", "cwd": "/tmp", "preview": "", "modelProvider": "openai",
                        "createdAt": 1, "updatedAt": 2, "ephemeral": false, "status": ["type": "active"],
                        "turns": [["id": "A", "status": "completed"], ["id": "B", "status": "inProgress"]]]]]
                }
                var data = try JSONSerialization.data(withJSONObject: response)
                data.append(10)
                client.handleIncomingData(data)
            }
        }
        if scenario == "disconnect" {
            do {
                _ = try await client.latestTurn(threadID: "attached")
                Issue.record("Expected disconnection")
            } catch CodexAppServerError.disconnected { }
        } else {
            #expect(try await client.latestTurn(threadID: "attached")?.id == (scenario == "empty" ? nil : "B"))
        }
        try await server.value
    }

    @Test
    func desktopExecutableResolvesBothBundleLayoutsWithoutUsingPathCLI() {
        let bundle = URL(fileURLWithPath: "/Applications/Renamed Desktop.app")
        let nested = bundle.appendingPathComponent("Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex")
        let legacy = bundle.appendingPathComponent("Contents/Resources/codex")
        #expect(CodexAppServerClient.executableURL(in: bundle, isExecutable: { $0 == nested.path }) == nested)
        #expect(CodexAppServerClient.executableURL(in: bundle, isExecutable: { $0 == legacy.path }) == legacy)
        #expect(CodexAppServerClient.executableURL(in: bundle, isExecutable: { _ in true }) == nested)
        #expect(CodexAppServerClient.executableURL(in: bundle, isExecutable: { _ in false }) == nil)
    }

    @Test
    func loadedThreadListUsesIDsAndPagination() throws {
        let page = try CodexAppServerClient.decodeLoadedThreadListResponse(
            Data(#"{"data":["thread-a","thread-b"],"nextCursor":"next"}"#.utf8)
        )
        #expect(page.ids == ["thread-a", "thread-b"])
        #expect(page.threads.isEmpty)
        #expect(page.nextCursor == "next")
        #expect(throws: DecodingError.self) {
            try CodexAppServerClient.decodeLoadedThreadListResponse(Data(#"{"unexpected":[]}"#.utf8))
        }
    }

    @Test
    func loadedThreadsAreReadWithoutHydratingTurnHistory() async throws {
        let client = CodexAppServerClient()
        let pipe = Pipe()
        client.stdin = pipe.fileHandleForWriting
        client.requestTimeoutSeconds = 2
        defer {
            client.stop()
            try? pipe.fileHandleForWriting.close()
            try? pipe.fileHandleForReading.close()
        }
        let server = runMockServer { () throws -> [String] in
            var methods: [String] = []
            for _ in 0..<3 {
                let data = pipe.fileHandleForReading.availableData
                let request = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
                let method = try #require(request["method"] as? String)
                methods.append(method)
                let params = try #require(request["params"] as? [String: Any])
                let result: [String: Any]
                if method == "thread/read" {
                    #expect(params["threadId"] as? String == "desktop-session")
                    #expect(params["includeTurns"] as? Bool == false)
                    result = ["thread": ["id": "desktop-session", "cwd": "/tmp/project", "preview": "Fix detection", "modelProvider": "openai", "createdAt": 1, "updatedAt": 2, "ephemeral": false, "status": ["type": "idle"], "source": "vscode"]]
                } else if methods.count == 1 {
                    result = ["data": ["desktop-session"], "nextCursor": "next"]
                } else {
                    #expect(params["cursor"] as? String == "next")
                    result = ["data": [], "nextCursor": NSNull()]
                }
                var response = try JSONSerialization.data(withJSONObject: ["id": try #require(request["id"] as? Int), "result": result])
                response.append(10)
                client.handleIncomingData(response)
            }
            return methods
        }
        let threads = try await client.listLoadedThreads()
        #expect(threads.map(\.id) == ["desktop-session"])
        #expect(try await server.value == ["thread/loaded/list", "thread/read", "thread/loaded/list"])
    }

    @Test(arguments: ["data", "threads"])
    func threadListDecodesCurrentAndLegacyResponseKeys(responseKey: String) throws {
        let response = """
        {
          "\(responseKey)": [{
            "id": "desktop-session",
            "cwd": "/Users/u/project",
            "preview": "Fix desktop detection",
            "modelProvider": "openai",
            "createdAt": 1,
            "updatedAt": 2,
            "ephemeral": false,
            "status": { "type": "idle" },
            "source": "vscode"
          }]
        }
        """

        let threads = try CodexAppServerClient.decodeThreadListResponse(Data(response.utf8))

        #expect(threads.count == 1)
        #expect(threads.first?.id == "desktop-session")
        #expect(threads.first?.source == .vscode)
    }

    @Test(arguments: [false, true])
    func loadedThreadReadsSkipUnloadedThreadsButPropagateDisconnect(disconnect: Bool) async throws {
        let client = CodexAppServerClient()
        let pipe = Pipe()
        client.stdin = pipe.fileHandleForWriting
        client.requestTimeoutSeconds = 2
        defer {
            client.stop()
            try? pipe.fileHandleForWriting.close()
            try? pipe.fileHandleForReading.close()
        }
        let server = runMockServer {
            for index in 0..<2 {
                let request = try #require(JSONSerialization.jsonObject(with: pipe.fileHandleForReading.availableData) as? [String: Any])
                let id = try #require(request["id"] as? Int)
                if index == 1 && disconnect {
                    client.stop()
                    return
                }
                let response: [String: Any] = index == 0
                    ? ["id": id, "result": ["data": ["unloaded-thread"]]]
                    : ["id": id, "error": ["code": -32600, "message": "Thread no longer loaded"]]
                var data = try JSONSerialization.data(withJSONObject: response)
                data.append(10)
                client.handleIncomingData(data)
            }
        }
        if disconnect {
            do {
                _ = try await client.listLoadedThreads()
                Issue.record("Expected a disconnected error")
            } catch CodexAppServerError.disconnected {
                // Transport failure must reach the coordinator.
            }
        } else {
            #expect(try await client.listLoadedThreads().isEmpty)
        }
        try await server.value
    }

    @Test
    func outputHandlersUnregisterAtEndOfFile() async throws {
        let client = CodexAppServerClient()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        defer {
            try? stdoutPipe.fileHandleForReading.close()
            try? stderrPipe.fileHandleForReading.close()
        }

        client.configureOutputHandlers(
            stdout: stdoutPipe.fileHandleForReading,
            stderr: stderrPipe.fileHandleForReading
        )

        try stdoutPipe.fileHandleForWriting.close()
        try stderrPipe.fileHandleForWriting.close()

        #expect(await waitUntil {
            stdoutPipe.fileHandleForReading.readabilityHandler == nil
                && stderrPipe.fileHandleForReading.readabilityHandler == nil
        })
    }

    @Test
    func stopUnregistersOutputHandlers() throws {
        let client = CodexAppServerClient()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        defer {
            try? stdoutPipe.fileHandleForWriting.close()
            try? stderrPipe.fileHandleForWriting.close()
            try? stdoutPipe.fileHandleForReading.close()
            try? stderrPipe.fileHandleForReading.close()
        }

        client.configureOutputHandlers(
            stdout: stdoutPipe.fileHandleForReading,
            stderr: stderrPipe.fileHandleForReading
        )

        client.stop()

        #expect(stdoutPipe.fileHandleForReading.readabilityHandler == nil)
        #expect(stderrPipe.fileHandleForReading.readabilityHandler == nil)
    }

    private func waitUntil(
        timeout: Duration = .seconds(1),
        condition: () -> Bool
    ) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while clock.now < deadline {
            if condition() {
                return true
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }
}

/// Pipe reads block. Keep them off Swift's cooperative executor so small CI
/// runners can still schedule the client and its request timeout tasks.
private func runMockServer<T: Sendable>(
    _ operation: @escaping @Sendable () throws -> T
) -> Task<T, Error> {
    Task {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(with: Result(catching: operation))
            }
        }
    }
}
