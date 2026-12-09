import Foundation

public struct AntigravityHookInstallerManifest: Equatable, Codable, Sendable {
    public static let fileName = "open-island-antigravity-hooks-install.json"

    public var binaryPath: String
    public var installedAt: Date

    public init(binaryPath: String, installedAt: Date = .now) {
        self.binaryPath = binaryPath
        self.installedAt = installedAt
    }
}

public struct AntigravityHookFileMutation: Equatable, Sendable {
    public var contents: Data?
    public var changed: Bool
    public var hasManagedDefinition: Bool

    public init(contents: Data?, changed: Bool, hasManagedDefinition: Bool) {
        self.contents = contents
        self.changed = changed
        self.hasManagedDefinition = hasManagedDefinition
    }
}

public enum AntigravityHookInstallerError: Error, LocalizedError, Equatable {
    case invalidConfiguration
    case conflictingDefinition
    case configurationChanged

    public var errorDescription: String? {
        switch self {
        case .invalidConfiguration:
            "The existing ~/.gemini/config/hooks.json is not a plain JSON object (comments or trailing commas are left untouched)."
        case .conflictingDefinition:
            "The Antigravity hook named \(AntigravityHookInstaller.managedName) has been customized and was left untouched."
        case .configurationChanged:
            "Antigravity hooks.json changed while it was being updated. Try again."
        }
    }
}

/// Pure JSON transformer for Antigravity's global `~/.gemini/config/hooks.json`.
///
/// Antigravity Desktop App, Antigravity CLI (`agy`), and Antigravity IDE all
/// read top-level named hook definitions from `~/.gemini/config/hooks.json`.
/// Open Island owns only `managedName` (`"open-island-antigravity"`), preserves
/// every other user hook definition, and refuses to rewrite HuJSON files that
/// contain comments or trailing commas.
public enum AntigravityHookInstaller {
    public static let managedName = "open-island-antigravity"
    public static let managedTimeoutSeconds = 5

    public static func hookCommand(for binaryPath: String, event: AntigravityHookEvent) -> String {
        "\(shellQuote(binaryPath)) --source antigravity --event \(event.rawValue)"
    }

    public static func managedDefinition(
        binaryPath: String,
        enabled: Bool = true,
        events: [AntigravityHookEvent] = AntigravityHookEvent.managedEvents
    ) -> [String: Any] {
        var definition: [String: Any] = ["enabled": enabled]
        for event in events {
            let handler: [String: Any] = [
                "type": "command",
                "command": hookCommand(for: binaryPath, event: event),
                "timeout": managedTimeoutSeconds,
            ]
            if event.usesMatcherGroup {
                definition[event.rawValue] = [["matcher": "*", "hooks": [handler]]]
            } else {
                definition[event.rawValue] = [handler]
            }
        }
        return definition
    }

    public static func installHooksJSON(
        existingData: Data?,
        binaryPath: String
    ) throws -> AntigravityHookFileMutation {
        var root = try loadRootObject(from: existingData)
        if let existingEntry = root[managedName] {
            guard let definition = existingEntry as? [String: Any],
                  ownsDefinition(definition, expectedBinaryPath: binaryPath) else {
                throw AntigravityHookInstallerError.conflictingDefinition
            }
        }

        let target = managedDefinition(binaryPath: binaryPath)
        if let existingDefinition = root[managedName] as? [String: Any],
           NSDictionary(dictionary: existingDefinition).isEqual(to: target) {
            return AntigravityHookFileMutation(
                contents: existingData,
                changed: false,
                hasManagedDefinition: true
            )
        }

        root[managedName] = target
        return AntigravityHookFileMutation(
            contents: try serialize(root),
            changed: true,
            hasManagedDefinition: true
        )
    }

    public static func uninstallHooksJSON(
        existingData: Data?,
        expectedBinaryPath: String? = nil
    ) throws -> AntigravityHookFileMutation {
        guard let existingData, !existingData.isEmpty else {
            return AntigravityHookFileMutation(contents: nil, changed: false, hasManagedDefinition: false)
        }

        var root = try loadRootObject(from: existingData)
        guard let existingEntry = root[managedName] else {
            return AntigravityHookFileMutation(contents: existingData, changed: false, hasManagedDefinition: false)
        }
        guard let definition = existingEntry as? [String: Any],
              ownsDefinition(definition, expectedBinaryPath: expectedBinaryPath) else {
            throw AntigravityHookInstallerError.conflictingDefinition
        }

        root.removeValue(forKey: managedName)
        return AntigravityHookFileMutation(
            contents: root.isEmpty ? nil : try serialize(root),
            changed: true,
            hasManagedDefinition: false
        )
    }

    public static func inspect(
        data: Data?,
        expectedBinaryPath: String?
    ) throws -> (hasManagedDefinition: Bool, matchesCurrent: Bool, isEnabled: Bool) {
        let root = try loadRootObject(from: data)
        guard let entry = root[managedName] as? [String: Any],
              ownsDefinition(entry, expectedBinaryPath: expectedBinaryPath) else {
            return (false, false, false)
        }

        let isEnabled = (entry["enabled"] as? Bool) ?? true
        guard isEnabled, let expectedBinaryPath else {
            return (true, false, isEnabled)
        }

        let expected = managedDefinition(binaryPath: expectedBinaryPath)
        return (true, NSDictionary(dictionary: entry).isEqual(to: expected), true)
    }

    /// True only when every event handler in `entry` is an Open Island Antigravity
    /// command hook and no unknown keys were added by the user.
    public static func ownsDefinition(_ entry: [String: Any], expectedBinaryPath: String? = nil) -> Bool {
        let allowedKeys = Set(AntigravityHookEvent.allCases.map(\.rawValue) + ["enabled"])
        guard !entry.isEmpty, Set(entry.keys).isSubset(of: allowedKeys) else {
            return false
        }
        if let enabled = entry["enabled"], !(enabled is Bool) {
            return false
        }

        var foundAnyHandler = false
        for (key, value) in entry where key != "enabled" {
            guard let event = AntigravityHookEvent(rawValue: key),
                  let items = value as? [Any],
                  !items.isEmpty else {
                return false
            }
            let expectedCommand = expectedBinaryPath.map { hookCommand(for: $0, event: event) }
            if event.usesMatcherGroup {
                for item in items {
                    guard let group = item as? [String: Any],
                          let hooks = group["hooks"] as? [Any],
                          !hooks.isEmpty else {
                        return false
                    }
                    let allowedGroupKeys: Set<String> = ["matcher", "hooks"]
                    guard Set(group.keys).isSubset(of: allowedGroupKeys) else { return false }
                    for hook in hooks {
                        guard isOpenIslandHandler(hook, expectedCommand: expectedCommand) else { return false }
                        foundAnyHandler = true
                    }
                }
            } else {
                for hook in items {
                    guard isOpenIslandHandler(hook, expectedCommand: expectedCommand) else { return false }
                    foundAnyHandler = true
                }
            }
        }
        return foundAnyHandler
    }

    private static func isOpenIslandHandler(_ raw: Any, expectedCommand: String?) -> Bool {
        guard let hook = raw as? [String: Any],
              let command = hook["command"] as? String else {
            return false
        }
        let allowedHandlerKeys: Set<String> = ["type", "command", "timeout"]
        guard Set(hook.keys).isSubset(of: allowedHandlerKeys) else { return false }
        if let type = hook["type"] {
            guard let stringType = type as? String, stringType == "command" else {
                return false
            }
        }
        if let rawTimeout = hook["timeout"] {
            guard CFGetTypeID(rawTimeout as CFTypeRef) != CFBooleanGetTypeID(),
                  let timeout = rawTimeout as? Int,
                  timeout == managedTimeoutSeconds else {
                return false
            }
        }
        if let expectedCommand, command == expectedCommand {
            return true
        }
        guard let tokens = parseSingleShellCommand(command),
              let executable = tokens.first else {
            return false
        }
        let executableName = URL(fileURLWithPath: executable).lastPathComponent.lowercased()
        let allowedExecutables: Set<String> = [
            "openislandhooks",
            "openislandantigravityhooks",
            "open-island-bridge",
        ]
        guard allowedExecutables.contains(executableName) else { return false }
        let args = Array(tokens.dropFirst())
        if args == ["--source", "antigravity"] {
            return true
        }
        if args.count == 4,
           args[0] == "--source",
           args[1] == "antigravity",
           args[2] == "--event",
           AntigravityHookEvent(rawValue: args[3]) != nil {
            return true
        }
        return false
    }

    private static func parseSingleShellCommand(_ command: String) -> [String]? {
        var tokens: [String] = []
        var current = ""
        var hasToken = false
        var inSingleQuotes = false
        var index = command.startIndex

        while index < command.endIndex {
            let ch = command[index]
            if inSingleQuotes {
                if ch == "'" {
                    inSingleQuotes = false
                } else {
                    current.append(ch)
                }
                index = command.index(after: index)
                continue
            }

            switch ch {
            case "'":
                inSingleQuotes = true
                hasToken = true
            case " ", "\t":
                if hasToken {
                    tokens.append(current)
                    current = ""
                    hasToken = false
                }
            case "\\":
                let next = command.index(after: index)
                guard next < command.endIndex else { return nil }
                let escaped = command[next]
                guard escaped != "\n" && escaped != "\r" else { return nil }
                current.append(escaped)
                hasToken = true
                index = next
            case "&", "|", ";", "`", "$", "(", ")", "<", ">", "\n", "\r", "\"":
                return nil
            default:
                current.append(ch)
                hasToken = true
            }
            index = command.index(after: index)
        }

        guard !inSingleQuotes else { return nil }
        if hasToken {
            tokens.append(current)
        }
        return tokens
    }

    private static func loadRootObject(from data: Data?) throws -> [String: Any] {
        guard let data, !data.isEmpty else { return [:] }
        // Antigravity also accepts comments and trailing commas (HuJSON).
        // `JSONSerialization` intentionally rejects them so we never silently
        // discard user comments or formatting.
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let root = object as? [String: Any] else {
            throw AntigravityHookInstallerError.invalidConfiguration
        }
        return root
    }

    private static func serialize(_ object: [String: Any]) throws -> Data {
        var data = try JSONSerialization.data(
            withJSONObject: object,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        )
        data.append(UInt8(ascii: "\n"))
        return data
    }

    private static func shellQuote(_ string: String) -> String {
        guard !string.isEmpty else { return "''" }
        return "'\(string.replacingOccurrences(of: "'", with: "'\\''"))'"
    }
}

public struct AntigravityHookInstallationStatus: Equatable, Sendable {
    public var configDirectory: URL
    public var hooksURL: URL
    public var manifestURL: URL
    public var hooksBinaryURL: URL?
    /// True when the Open Island managed definition exists in `hooks.json`
    /// (even if disabled, outdated, or the helper binary is missing).
    public var hasManagedDefinition: Bool
    /// True only when the managed definition is enabled, matches the current
    /// managed schema/command, and the installed helper binary is executable.
    public var managedHooksPresent: Bool
    public var manifest: AntigravityHookInstallerManifest?

    public var updateAvailable: Bool {
        hasManagedDefinition && !managedHooksPresent
    }

    public init(
        configDirectory: URL,
        hooksURL: URL,
        manifestURL: URL,
        hooksBinaryURL: URL?,
        hasManagedDefinition: Bool,
        managedHooksPresent: Bool,
        manifest: AntigravityHookInstallerManifest?
    ) {
        self.configDirectory = configDirectory
        self.hooksURL = hooksURL
        self.manifestURL = manifestURL
        self.hooksBinaryURL = hooksBinaryURL
        self.hasManagedDefinition = hasManagedDefinition
        self.managedHooksPresent = managedHooksPresent
        self.manifest = manifest
    }
}

public final class AntigravityHookInstallationManager: @unchecked Sendable {
    public static var defaultConfigDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".gemini/config", isDirectory: true)
    }

    public let configDirectory: URL
    public let managedHooksBinaryURL: URL
    private let fileManager: FileManager

    public init(
        configDirectory: URL = AntigravityHookInstallationManager.defaultConfigDirectory,
        managedHooksBinaryURL: URL = ManagedHooksBinary.defaultURL(),
        fileManager: FileManager = .default
    ) {
        self.configDirectory = configDirectory.standardizedFileURL
        self.managedHooksBinaryURL = managedHooksBinaryURL.standardizedFileURL
        self.fileManager = fileManager
    }

    public var hooksURL: URL {
        configDirectory.appendingPathComponent("hooks.json")
    }

    public var manifestURL: URL {
        configDirectory.appendingPathComponent(AntigravityHookInstallerManifest.fileName)
    }

    public func status(hooksBinaryURL: URL? = nil) throws -> AntigravityHookInstallationStatus {
        let existingData = try readExistingData()
        let manifest = loadManifest()
        let binaryIsExecutable = fileManager.isExecutableFile(atPath: managedHooksBinaryURL.path)
        let inspection = try AntigravityHookInstaller.inspect(
            data: existingData,
            expectedBinaryPath: managedHooksBinaryURL.path
        )
        let resolvedBinaryURL: URL?
        if binaryIsExecutable {
            resolvedBinaryURL = managedHooksBinaryURL
        } else {
            resolvedBinaryURL = hooksBinaryURL?.standardizedFileURL
        }

        return AntigravityHookInstallationStatus(
            configDirectory: configDirectory,
            hooksURL: hooksURL,
            manifestURL: manifestURL,
            hooksBinaryURL: resolvedBinaryURL,
            hasManagedDefinition: inspection.hasManagedDefinition,
            managedHooksPresent: inspection.matchesCurrent && binaryIsExecutable,
            manifest: manifest
        )
    }

    @discardableResult
    public func install(hooksBinaryURL: URL) throws -> AntigravityHookInstallationStatus {
        let originalData = try readExistingData()
        // Validate hooks.json and ownership before modifying the managed binary.
        _ = try AntigravityHookInstaller.installHooksJSON(
            existingData: originalData,
            binaryPath: managedHooksBinaryURL.path
        )

        let installedBinaryURL = try ManagedHooksBinary.install(
            from: hooksBinaryURL,
            to: managedHooksBinaryURL,
            fileManager: fileManager
        )
        let mutation = try AntigravityHookInstaller.installHooksJSON(
            existingData: originalData,
            binaryPath: installedBinaryURL.path
        )
        if mutation.changed {
            try writeConfiguration(mutation.contents, replacing: originalData)
        }
        try writeManifestIfNeeded(binaryPath: installedBinaryURL.path)
        return try status(hooksBinaryURL: installedBinaryURL)
    }

    /// Refreshes an existing, enabled Open Island Antigravity definition without
    /// enrolling new users or touching a disabled/user-customized definition.
    @discardableResult
    public func updateIfNeeded(hooksBinaryURL: URL) throws -> Bool {
        let originalData = try readExistingData()
        let inspection = try AntigravityHookInstaller.inspect(
            data: originalData,
            expectedBinaryPath: managedHooksBinaryURL.path
        )
        guard inspection.hasManagedDefinition, inspection.isEnabled else {
            return false
        }

        let updatedBinary: Bool
        if fileManager.isExecutableFile(atPath: managedHooksBinaryURL.path) {
            updatedBinary = try ManagedHooksBinary.updateIfNeeded(
                from: hooksBinaryURL,
                to: managedHooksBinaryURL,
                fileManager: fileManager
            )
        } else {
            _ = try ManagedHooksBinary.install(
                from: hooksBinaryURL,
                to: managedHooksBinaryURL,
                fileManager: fileManager
            )
            updatedBinary = true
        }

        let mutation = try AntigravityHookInstaller.installHooksJSON(
            existingData: originalData,
            binaryPath: managedHooksBinaryURL.path
        )
        if mutation.changed {
            try writeConfiguration(mutation.contents, replacing: originalData)
        }
        try writeManifestIfNeeded(binaryPath: managedHooksBinaryURL.path)
        return updatedBinary || mutation.changed
    }

    @discardableResult
    public func uninstall() throws -> AntigravityHookInstallationStatus {
        let originalData = try readExistingData()
        let mutation = try AntigravityHookInstaller.uninstallHooksJSON(
            existingData: originalData,
            expectedBinaryPath: loadManifest()?.binaryPath ?? managedHooksBinaryURL.path
        )
        if mutation.changed {
            try writeConfiguration(mutation.contents, replacing: originalData)
        }
        if fileManager.fileExists(atPath: manifestURL.path) {
            try fileManager.removeItem(at: manifestURL)
        }
        return try status()
    }

    private func readExistingData() throws -> Data? {
        do {
            return try Data(contentsOf: hooksURL)
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        }
    }

    private func writeConfiguration(_ contents: Data?, replacing original: Data?) throws {
        guard try readExistingData() == original else {
            throw AntigravityHookInstallerError.configurationChanged
        }

        let targetURL = hooksURL.resolvingSymlinksInPath()
        try fileManager.createDirectory(
            at: targetURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        if let original {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime]
            let timestamp = formatter.string(from: .now).replacingOccurrences(of: ":", with: "-")
            let backupURL = targetURL.appendingPathExtension("backup.\(timestamp)-\(UUID().uuidString.prefix(8))")
            try original.write(to: backupURL, options: .withoutOverwriting)
        }

        if let contents {
            try contents.write(to: targetURL, options: .atomic)
        } else if fileManager.fileExists(atPath: targetURL.path) {
            try fileManager.removeItem(at: targetURL)
        }
    }

    private func loadManifest() -> AntigravityHookInstallerManifest? {
        guard fileManager.fileExists(atPath: manifestURL.path),
              let data = try? Data(contentsOf: manifestURL) else {
            return nil
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(AntigravityHookInstallerManifest.self, from: data)
    }

    private func writeManifestIfNeeded(binaryPath: String) throws {
        if loadManifest()?.binaryPath == binaryPath {
            return
        }
        try fileManager.createDirectory(at: configDirectory, withIntermediateDirectories: true)
        let manifest = AntigravityHookInstallerManifest(binaryPath: binaryPath)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(manifest).write(to: manifestURL, options: .atomic)
    }
}
