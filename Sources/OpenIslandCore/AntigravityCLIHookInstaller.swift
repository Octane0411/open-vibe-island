import Foundation

public enum AntigravityCLIHookInstallerError: Error, LocalizedError {
    case invalidHooksJSON

    public var errorDescription: String? {
        switch self {
        case .invalidHooksJSON:
            "The existing ~/.gemini/config/hooks.json is not a plain JSON object. Open Island leaves it unchanged."
        }
    }
}

public struct AntigravityCLIHookFileMutation: Equatable, Sendable {
    public var contents: Data?
    public var changed: Bool
    public var managedHooksPresent: Bool
}

/// Edits the global Antigravity hooks file. Each top-level key is a named hook
/// definition; Open Island owns only `managedName` and leaves every other
/// definition untouched.
public enum AntigravityCLIHookInstaller {
    public static let managedName = "open-island-antigravity-cli"
    static let timeoutSeconds = 10

    public static func hookCommand(for binaryPath: String) -> String {
        "\(shellQuote(binaryPath)) --source antigravity-cli"
    }

    public static func installHooksJSON(
        existingData: Data?,
        hookCommand: String
    ) throws -> AntigravityCLIHookFileMutation {
        var root = try loadRootObject(from: existingData)
        let handler: [String: Any] = [
            "type": "command",
            "command": hookCommand,
            "timeout": timeoutSeconds,
        ]
        var definition: [String: Any] = ["enabled": true]
        // All subscribed events are flat (non-tool) events in agy's schema.
        for event in AntigravityCLIHooks.subscribedEvents {
            definition[event] = [handler]
        }

        let changed = !NSDictionary(dictionary: root[managedName] as? [String: Any] ?? [:])
            .isEqual(to: definition)
        root[managedName] = definition
        return AntigravityCLIHookFileMutation(
            contents: try serialize(root),
            changed: changed,
            managedHooksPresent: true
        )
    }

    public static func uninstallHooksJSON(existingData: Data?) throws -> AntigravityCLIHookFileMutation {
        guard let existingData, !existingData.isEmpty else {
            return AntigravityCLIHookFileMutation(contents: nil, changed: false, managedHooksPresent: false)
        }

        var root = try loadRootObject(from: existingData)
        guard root.removeValue(forKey: managedName) != nil else {
            return AntigravityCLIHookFileMutation(contents: existingData, changed: false, managedHooksPresent: false)
        }

        return AntigravityCLIHookFileMutation(
            contents: root.isEmpty ? nil : try serialize(root),
            changed: true,
            managedHooksPresent: false
        )
    }

    public static func managedHooksPresent(in data: Data?) -> Bool {
        guard let data, let root = try? loadRootObject(from: data) else { return false }
        return root[managedName] != nil
    }

    private static func loadRootObject(from data: Data?) throws -> [String: Any] {
        guard let data, !data.isEmpty else { return [:] }
        // agy also accepts comments and trailing commas (HuJSON). Refuse to
        // rewrite such a file rather than drop the user's formatting.
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let root = object as? [String: Any] else {
            throw AntigravityCLIHookInstallerError.invalidHooksJSON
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
        "'\(string.replacingOccurrences(of: "'", with: "'\"'\"'"))'"
    }
}

public struct AntigravityCLIHookInstallationStatus: Equatable, Sendable {
    public var configDirectory: URL
    public var hooksURL: URL
    public var hooksBinaryURL: URL?
    public var managedHooksPresent: Bool
}

public final class AntigravityCLIHookInstallationManager: @unchecked Sendable {
    public static var defaultConfigDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".gemini/config", isDirectory: true)
    }

    public let configDirectory: URL
    public let managedHooksBinaryURL: URL
    private let fileManager: FileManager

    public init(
        configDirectory: URL = AntigravityCLIHookInstallationManager.defaultConfigDirectory,
        managedHooksBinaryURL: URL = ManagedHooksBinary.defaultURL(),
        fileManager: FileManager = .default
    ) {
        self.configDirectory = configDirectory.standardizedFileURL
        self.managedHooksBinaryURL = managedHooksBinaryURL.standardizedFileURL
        self.fileManager = fileManager
    }

    private var hooksURL: URL {
        configDirectory.appendingPathComponent("hooks.json")
    }

    public func status(hooksBinaryURL: URL? = nil) -> AntigravityCLIHookInstallationStatus {
        AntigravityCLIHookInstallationStatus(
            configDirectory: configDirectory,
            hooksURL: hooksURL,
            hooksBinaryURL: hooksBinaryURL?.standardizedFileURL
                ?? (fileManager.isExecutableFile(atPath: managedHooksBinaryURL.path) ? managedHooksBinaryURL : nil),
            managedHooksPresent: AntigravityCLIHookInstaller.managedHooksPresent(in: try? Data(contentsOf: hooksURL))
        )
    }

    @discardableResult
    public func install(hooksBinaryURL: URL) throws -> AntigravityCLIHookInstallationStatus {
        // Validate the existing file before copying the helper binary.
        let existing = try? Data(contentsOf: hooksURL)
        _ = try AntigravityCLIHookInstaller.installHooksJSON(existingData: existing, hookCommand: "")

        try fileManager.createDirectory(at: configDirectory, withIntermediateDirectories: true)
        let installedBinaryURL = try ManagedHooksBinary.install(
            from: hooksBinaryURL,
            to: managedHooksBinaryURL,
            fileManager: fileManager
        )
        let mutation = try AntigravityCLIHookInstaller.installHooksJSON(
            existingData: existing,
            hookCommand: AntigravityCLIHookInstaller.hookCommand(for: installedBinaryURL.path)
        )
        try apply(mutation)
        return status(hooksBinaryURL: installedBinaryURL)
    }

    @discardableResult
    public func uninstall() throws -> AntigravityCLIHookInstallationStatus {
        let mutation = try AntigravityCLIHookInstaller.uninstallHooksJSON(
            existingData: try? Data(contentsOf: hooksURL)
        )
        try apply(mutation)
        return status()
    }

    private func apply(_ mutation: AntigravityCLIHookFileMutation) throws {
        guard mutation.changed else { return }

        if fileManager.fileExists(atPath: hooksURL.path) {
            try backupFile(at: hooksURL)
        }
        if let contents = mutation.contents {
            try contents.write(to: hooksURL, options: .atomic)
        } else if fileManager.fileExists(atPath: hooksURL.path) {
            try fileManager.removeItem(at: hooksURL)
        }
    }

    private func backupFile(at url: URL) throws {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        let timestamp = formatter.string(from: .now).replacingOccurrences(of: ":", with: "-")
        let backupURL = url.appendingPathExtension("backup.\(timestamp)")
        if fileManager.fileExists(atPath: backupURL.path) {
            try fileManager.removeItem(at: backupURL)
        }
        try fileManager.copyItem(at: url, to: backupURL)
    }
}
