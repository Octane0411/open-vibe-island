import Foundation

/// Persists recent Antigravity session snapshots across Open Island restarts
/// (24-hour retention window, matching other local session registries).
public final class AntigravitySessionRegistry: @unchecked Sendable {
    public static var defaultFileURL: URL {
        CodexSessionStore.defaultDirectoryURL.appendingPathComponent("antigravity-session-registry.json")
    }

    private let fileURL: URL
    private let lock = NSLock()

    public init(fileURL: URL = AntigravitySessionRegistry.defaultFileURL) {
        self.fileURL = fileURL
    }

    public static func recentSessions(in sessions: [AgentSession], at now: Date = .now) -> [AgentSession] {
        let cutoff = now.addingTimeInterval(-AntigravityRuntime.sessionRetention)
        return sessions.filter {
            $0.tool == .antigravity
                && !$0.isDemoSession
                && !$0.isSessionEnded
                && $0.updatedAt >= cutoff
        }
    }

    public func load() throws -> [AgentSession] {
        try lock.withLock {
            let data: Data
            do {
                data = try Data(contentsOf: fileURL)
            } catch CocoaError.fileReadNoSuchFile {
                return []
            }

            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try decoder.decode([AgentSession].self, from: data)
        }
    }

    public func save(_ sessions: [AgentSession]) throws {
        try lock.withLock {
            // A cancelled debounce must not overwrite a newer snapshot.
            try Task.checkCancellation()
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(Self.recentSessions(in: sessions))
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try data.write(to: fileURL, options: .atomic)
        }
    }

    public static func restorableSession(_ snapshot: AgentSession) -> AgentSession {
        var session = snapshot
        session.isHookManaged = true
        if session.antigravityMetadata?.surface == .desktop,
           let target = session.jumpTarget,
           target.terminalApp != AntigravityRuntime.desktopAppName {
            let shortID = session.id
                .replacingOccurrences(of: "antigravity:", with: "")
                .prefix(8)
            session.jumpTarget = JumpTarget(
                terminalApp: AntigravityRuntime.desktopAppName,
                workspaceName: target.workspaceName,
                paneTitle: "Antigravity \(shortID)",
                workingDirectory: target.workingDirectory
            )
        }
        session.markAntigravityDisconnected()
        return session
    }
}
