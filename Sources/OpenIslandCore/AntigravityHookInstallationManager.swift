import Foundation

public struct AntigravityHookInstallationManager: Sendable {
    public static let managedName = "open-island-antigravity-desktop"

    public let hooksURL: URL
    private let managedBinaryURL: URL

    public init(
        hooksURL: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".gemini/config/hooks.json"),
        managedBinaryURL: URL = ManagedHooksBinary.defaultURL()
            .deletingLastPathComponent().appendingPathComponent("OpenIslandAntigravityHooks")
    ) {
        self.hooksURL = hooksURL
        self.managedBinaryURL = managedBinaryURL.standardizedFileURL
    }

    public func isInstalled() throws -> Bool {
        let root = try readConfiguration().root
        guard let entry = root[Self.managedName] as? [String: Any] else { return false }
        return matches(entry) && FileManager.default.isExecutableFile(atPath: managedBinaryURL.path)
    }

    public func install(hooksBinaryURL: URL) throws {
        let current = try readConfiguration()
        if let entry = current.root[Self.managedName] {
            guard let definition = entry as? [String: Any],
                  ownsDefinition(definition) else {
                throw ConfigurationError.conflictingDefinition
            }
        }

        _ = try ManagedHooksBinary.install(
            from: hooksBinaryURL, to: managedBinaryURL, fileManager: .default
        )

        var root = current.root
        if let definition = root[Self.managedName] as? [String: Any], matches(definition) {
            return
        }
        root[Self.managedName] = managedDefinition()
        try writeConfiguration(root, replacing: current.data)
    }

    /// Refreshes existing, enabled Open Island hooks without enrolling a new
    /// installation or replacing a user-edited definition.
    public func updateIfNeeded(hooksBinaryURL: URL) throws -> Bool {
        let current = try readConfiguration()
        guard let definition = current.root[Self.managedName] as? [String: Any],
              definition["enabled"] as? Bool == true,
              ownsDefinition(definition) else { return false }

        let updatedBinary: Bool
        if FileManager.default.isExecutableFile(atPath: managedBinaryURL.path) {
            updatedBinary = try ManagedHooksBinary.updateIfNeeded(from: hooksBinaryURL, to: managedBinaryURL)
        } else {
            try ManagedHooksBinary.install(from: hooksBinaryURL, to: managedBinaryURL)
            updatedBinary = true
        }

        guard !matches(definition) else { return updatedBinary }
        var root = current.root
        root[Self.managedName] = managedDefinition()
        try writeConfiguration(root, replacing: current.data)
        return true
    }

    public func uninstall() throws {
        let current = try readConfiguration()
        guard let entry = current.root[Self.managedName] else { return }
        guard let definition = entry as? [String: Any],
              ownsDefinition(definition) else {
            throw ConfigurationError.conflictingDefinition
        }

        var root = current.root
        root.removeValue(forKey: Self.managedName)
        try writeConfiguration(root, replacing: current.data)
    }

    private func managedDefinition(
        enabled: Bool = true,
        includeToolProgress: Bool = true
    ) -> [String: Any] {
        let path = managedBinaryURL.path.replacingOccurrences(of: "'", with: "'\\''")
        var definition: [String: Any] = ["enabled": enabled]
        for event in AntigravityHookEvent.allCases {
            let handler: [String: Any] = [
                "type": "command",
                "command": "'\(path)' --source antigravity --event \(event.rawValue)",
                "timeout": 2,
            ]
            switch event {
            case .preToolUse:
                if includeToolProgress {
                    definition[event.rawValue] = [["matcher": "*", "hooks": [handler]]]
                }
            case .preInvocation, .stop:
                definition[event.rawValue] = [handler]
            }
        }
        return definition
    }

    private func matches(_ entry: [String: Any]) -> Bool {
        NSDictionary(dictionary: entry).isEqual(to: managedDefinition())
    }

    private func ownsDefinition(_ entry: [String: Any]) -> Bool {
        guard let enabled = entry["enabled"] as? Bool else { return false }
        let definition = NSDictionary(dictionary: entry)
        return definition.isEqual(to: managedDefinition(enabled: enabled))
            || definition.isEqual(to: managedDefinition(enabled: enabled, includeToolProgress: false))
    }

    private func readConfiguration() throws -> (data: Data?, root: [String: Any]) {
        let data: Data
        do {
            data = try Data(contentsOf: hooksURL)
        } catch CocoaError.fileReadNoSuchFile {
            return (nil, [:])
        }
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ConfigurationError.invalidConfiguration
        }
        return (data, root)
    }

    private func writeConfiguration(_ root: [String: Any], replacing original: Data?) throws {
        let data = try JSONSerialization.data(
            withJSONObject: root, options: [.prettyPrinted, .sortedKeys]
        )
        guard try readConfiguration().data == original else {
            throw ConfigurationError.configurationChanged
        }
        let fileManager = FileManager.default
        let url = hooksURL.resolvingSymlinksInPath()
        try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let original {
            let backup = url.appendingPathExtension("open-island-backup.\(UUID().uuidString)")
            try original.write(to: backup, options: .withoutOverwriting)
        }
        try data.write(to: url, options: .atomic)
    }

    private enum ConfigurationError: LocalizedError {
        case invalidConfiguration
        case conflictingDefinition
        case configurationChanged

        var errorDescription: String? {
            switch self {
            case .invalidConfiguration:
                "Antigravity hooks.json must contain a JSON object."
            case .conflictingDefinition:
                "The Antigravity hook named \(AntigravityHookInstallationManager.managedName) has been customized."
            case .configurationChanged:
                "Antigravity hooks.json changed while it was being edited. Try again."
            }
        }
    }
}
