import Darwin
import Dispatch
import Foundation
import Testing
@testable import OpenIslandCore

struct WatchEndpointDeliveryTests {
    @Test(arguments: ["missing", "present", "eof"])
    func receiveRequiresTheRequestedMarker(scenario: String) throws {
        var descriptors: [Int32] = [-1, -1]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0)
        defer { close(descriptors[0]); close(descriptors[1]) }
        let contents = "event: sessionCompleted\n\n"
        try writeAll(Data(contents.utf8), to: descriptors[0])
        try #require(shutdown(descriptors[0], SHUT_WR) == 0)
        if scenario == "missing" {
            #expect(throws: POSIXError(.ECONNRESET)) {
                try receiveWatchBytes(from: descriptors[1], until: "delivery-barrier")
            }
        } else {
            let marker: String? = scenario == "present" ? "sessionCompleted\n\n" : nil
            #expect(try receiveWatchBytes(from: descriptors[1], until: marker) == contents)
        }
    }

    @Test(arguments: ["completion", "permission", "question"])
    func disconnectedEventsRemainDeliverableAndConnectedDuplicatesAreSuppressed(kind: String) throws {
        let endpoint = WatchHTTPEndpoint()
        let relay = WatchNotificationRelay(endpoint: endpoint)
        relay.start()
        defer { relay.stop() }
        let deadline = Date.now.addingTimeInterval(5)
        while (endpoint.connectionSnapshotForTests().port ?? 0) == 0, Date.now < deadline { usleep(1_000) }
        let port = try #require(endpoint.connectionSnapshotForTests().port)
        try #require(port != 0)
        let timestamp = Date(timeIntervalSince1970: 10_000)
        var context = AgentSession(id: "endpoint-delivery", title: "Codex", tool: .codex,
            phase: .completed, summary: "Done", updatedAt: timestamp)
        context.completionEvidence = SessionCompletionEvidence(activity: timestamp.addingTimeInterval(-1), codexTurnID: "A")
        let session = context
        let event: AgentEvent
        let marker: String
        switch kind {
        case "permission":
            event = .permissionRequested(PermissionRequested(sessionID: session.id,
                request: PermissionRequest(title: "Approve", summary: "Tool", affectedPath: ""), timestamp: timestamp))
            marker = "event: permissionRequested\n"
        case "question":
            event = .questionAsked(QuestionAsked(sessionID: session.id,
                prompt: QuestionPrompt(title: "Choose", options: ["Yes"]), timestamp: timestamp))
            marker = "event: questionAsked\n"
        default:
            event = .sessionCompleted(SessionCompleted(sessionID: session.id, summary: "Done", timestamp: timestamp, codexTurnID: "A"))
            marker = "event: sessionCompleted\n"
        }
        relay.notifyEvent(event, session: session)
        // This queue barrier verifies that the disconnected dispatch ran.
        #expect(endpoint.connectionSnapshotForTests().count == 0)

        let pairing = try connectWatchClient(port: port)
        defer { close(pairing) }
        let body = try JSONSerialization.data(withJSONObject: ["code": endpoint.currentCode()])
        let request = "POST /pair HTTP/1.1\r\nHost: localhost\r\nContent-Length: \(body.count)\r\n\r\n"
        try writeAll(Data(request.utf8) + body, to: pairing)
        let response = try receiveWatchBytes(from: pairing, until: nil)
        let responseBody = try #require(response.components(separatedBy: "\r\n\r\n").last)
        let object = try JSONSerialization.jsonObject(with: Data(responseBody.utf8)) as? [String: String]
        let token = try #require(object?["token"])
        let stream = try connectWatchClient(port: port)
        defer { close(stream) }
        try writeAll(Data("GET /events HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer \(token)\r\n\r\n".utf8), to: stream)
        _ = try receiveWatchBytes(from: stream, until: ": connected\n\n")
        #expect(endpoint.connectionSnapshotForTests().count == 1)
        DispatchQueue.concurrentPerform(iterations: 4) { _ in
            if case let .sessionCompleted(payload) = event {
                relay.notifyLateCompletion(payload, session: session)
            } else {
                relay.notifyEvent(.replayed(event), session: session)
            }
        }
        // A trailing frame bounds the duplicate assertion without a timeout.
        endpoint.pushEvent(.actionableStateResolved(WatchResolvedEvent(requestID: "delivery-barrier", sessionID: "delivery-barrier")))
        let delivered = try receiveWatchBytes(from: stream, until: "delivery-barrier")
        #expect(delivered.components(separatedBy: marker).count - 1 == 1)
    }
}

private func connectWatchClient(port: UInt16) throws -> Int32 {
    let descriptor = socket(AF_INET, SOCK_STREAM, 0)
    guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = port.bigEndian
    address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
    let result = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard result == 0 else {
        let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        close(descriptor)
        throw error
    }
    var timeout = timeval(tv_sec: 5, tv_usec: 0)
    var noSignal: Int32 = 1
    guard setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size)) == 0,
          setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0 else {
        let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        close(descriptor)
        throw error
    }
    return descriptor
}

private func receiveWatchBytes(from descriptor: Int32, until marker: String?) throws -> String {
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 8_192)
    while true {
        let count = Darwin.read(descriptor, &buffer, buffer.count)
        if count < 0 {
            if errno == EINTR { continue }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        if count == 0 {
            guard marker == nil else { throw POSIXError(.ECONNRESET) }
            return String(decoding: data, as: UTF8.self)
        }
        data.append(contentsOf: buffer.prefix(count))
        let text = String(decoding: data, as: UTF8.self)
        if let marker, text.contains(marker) { return text }
    }
}
