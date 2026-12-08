import Foundation
import Testing
@testable import OpenIslandApp
import OpenIslandCore

@MainActor
struct AntigravitySessionDiscoveryTests {
    @Test
    func unreadableRegistryIsNotReplacedAtStartupOrByLaterEvents() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let file = dir.appendingPathComponent("antigravity-session-registry.json")
        let unsupported = Data(#"{"futureRegistryVersion":2,"sessions":[]}"#.utf8)
        try unsupported.write(to: file)

        let registry = AntigravitySessionRegistry(fileURL: file)
        let coordinator = SessionDiscoveryCoordinator(antigravitySessionRegistry: registry)
        var status: String?
        coordinator.onStatusMessage = { status = $0 }
        let payload = SessionDiscoveryCoordinator.StartupDiscoveryPayload(
            codexRecords: [], codexRecordsNeedPrune: false,
            claudeRecords: [], claudeRecordsNeedPrune: false,
            openCodeRecords: [], openCodeRecordsNeedPrune: false,
            cursorRecords: [], cursorRecordsNeedPrune: false,
            piRecords: [], piRecordsNeedPrune: false,
            antigravitySessions: Result { try registry.load() },
            discoveredCodexRecords: [], discoveredClaudeSessions: [],
            hooksBinaryURL: nil
        )

        coordinator.applyStartupDiscoveryPayload(payload)
        coordinator.scheduleAntigravitySessionPersistence()
        try await Task.sleep(for: .milliseconds(350))

        #expect(status?.contains("Failed to read Antigravity session registry") == true)
        #expect(try Data(contentsOf: file) == unsupported)
    }
}
