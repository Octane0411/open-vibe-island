import Foundation

public struct AntigravityHookInstallerManifest: Equatable, Codable, Sendable {
    public static let fileName = "open-island-antigravity-hooks-install.json"

    public var hookCommand: String
    public var installedAt: Date

    public init(hookCommand: String, installedAt: Date = .now) {
        self.hookCommand = hookCommand
        self.installedAt = installedAt
    }
}

public struct AntigravityHookFileMutation: Equatable, Sendable {
    public var contents: Data?
    public var changed: Bool
    public var managedHooksPresent: Bool

    public init(contents: Data?, changed: Bool, managedHooksPresent: Bool) {
        self.contents = contents
        self.changed = changed
        self.managedHooksPresent = managedHooksPresent
    }
}

public enum AntigravityHookInstallerError: Error, LocalizedError {
    case invalidHooksJSON

    public var errorDescription: String? {
        switch self {
        case .invalidHooksJSON:
            "The existing Antigravity hooks.json is not valid JSON."
        }
    }
}

/// Installs and uninstalls Open Island's managed lifecycle hooks inside
/// `~/.gemini/config/hooks.json`.
///
/// Antigravity merges top-level named hook objects in `hooks.json`
/// (`{ "<hook-name>": { "<Event>": [...] } }`), so keeping Open Island's
/// handlers under `"open-island"` leaves user-authored hook entries intact.
///
/// Managed v1 events are observation-only (`SessionStart`, `PreInvocation`,
/// `PostToolUse`, `PostInvocation`, `Stop`), avoiding synchronous `PreToolUse`
/// policy interference while preserving live activity and completion cards.
public enum AntigravityHookInstaller {
    public static let managedHookKey = "open-island"
    public static let managedTimeout = 10

    public static let flatEventNames = [
        "SessionStart",
        "PreInvocation",
        "PostInvocation",
        "Stop",
    ]

    public static let toolEventSpecs: [(name: String, matcher: String)] = [
        ("PostToolUse", "*"),
    ]

    public static var requiredEventNames: [String] {
        flatEventNames + toolEventSpecs.map(\.name)
    }

    private static let allKnownEventNames = Set([
        "SessionStart",
        "PreInvocation",
        "PreToolUse",
        "PostToolUse",
        "PostInvocation",
        "Stop",
    ])

    public static func hookCommand(for binaryPath: String) -> String {
        "\(shellQuote(binaryPath)) --source antigravity"
    }

    public static func installHooksJSON(
        existingData: Data? = nil,
        hookCommand: String
    ) throws -> AntigravityHookFileMutation {
        var rootObject = try loadRootObject(from: existingData)
        rootObject = removingManagedHooks(from: rootObject, removingCommand: hookCommand)

        var openIslandHook: [String: Any] = [:]
        for eventName in flatEventNames {
            openIslandHook[eventName] = [
                managedHandler(hookCommand: hookCommand, timeout: managedTimeout),
            ]
        }
        for spec in toolEventSpecs {
            openIslandHook[spec.name] = [
                [
                    "matcher": spec.matcher,
                    "hooks": [
                        managedHandler(hookCommand: hookCommand, timeout: managedTimeout),
                    ],
                ] as [String: Any],
            ]
        }

        rootObject[managedHookKey] = openIslandHook

        let data = try serialize(rootObject)
        return AntigravityHookFileMutation(
            contents: data,
            changed: data != existingData,
            managedHooksPresent: true
        )
    }

    public static func uninstallHooksJSON(
        existingData: Data?,
        managedCommand: String?
    ) throws -> AntigravityHookFileMutation {
        guard let existingData, !existingData.isEmpty else {
            return AntigravityHookFileMutation(contents: nil, changed: false, managedHooksPresent: false)
        }

        let rootObject = try loadRootObject(from: existingData)
        let cleaned = removingManagedHooks(from: rootObject, removingCommand: managedCommand)
        let contents = cleaned.isEmpty ? nil : try serialize(cleaned)

        return AntigravityHookFileMutation(
            contents: contents,
            changed: contents != existingData,
            managedHooksPresent: managedHooksPresent(in: contents, managedCommand: managedCommand)
        )
    }

    public static func managedHooksPresent(in data: Data?, managedCommand: String?) -> Bool {
        guard let data,
              let rootObject = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return false
        }

        for (_, rawHookSpec) in rootObject {
            guard let hookSpec = rawHookSpec as? [String: Any] else { continue }
            if let enabled = hookSpec["enabled"] as? Bool, !enabled {
                continue
            }

            let hasAllRequired = requiredEventNames.allSatisfy { eventName in
                eventHasManagedHandler(
                    eventName: eventName,
                    in: hookSpec,
                    managedCommand: managedCommand
                )
            }
            if hasAllRequired {
                return true
            }
        }

        return false
    }

    static func isOpenIslandManagedAntigravityCommand(
        _ command: String,
        managedCommand: String? = nil
    ) -> Bool {
        if let managedCommand, command == managedCommand {
            return true
        }

        let normalized = command.lowercased()
        guard normalized.contains("--source antigravity") else {
            return false
        }

        return normalized.contains("openislandhooks")
            || normalized.contains("open-island-bridge")
    }

    private static func isRemovableLegacyOrManagedCommand(
        _ command: String,
        managedCommand: String?
    ) -> Bool {
        if isOpenIslandManagedAntigravityCommand(command, managedCommand: managedCommand) {
            return true
        }

        let normalized = command.lowercased()
        guard normalized.contains("--source antigravity") else {
            return false
        }

        return normalized.contains("vibeislandhooks")
            || normalized.contains("vibe-island-bridge")
    }

    private static func removingManagedHooks(
        from rootObject: [String: Any],
        removingCommand managedCommand: String?
    ) -> [String: Any] {
        var result: [String: Any] = [:]

        for (hookName, rawHookSpec) in rootObject {
            guard var hookSpec = rawHookSpec as? [String: Any] else {
                result[hookName] = rawHookSpec
                continue
            }

            var changedThisSpec = false
            for eventName in allKnownEventNames {
                guard let entries = hookSpec[eventName] as? [Any] else { continue }

                let filtered: [Any]
                if eventName == "PreToolUse" || eventName == "PostToolUse" {
                    filtered = sanitizeGroupedEntries(entries, removingCommand: managedCommand)
                } else {
                    filtered = sanitizeFlatHandlers(entries, removingCommand: managedCommand)
                }

                if filtered.count != entries.count || eventWasMutated(original: entries, filtered: filtered) {
                    changedThisSpec = true
                }

                if filtered.isEmpty {
                    hookSpec.removeValue(forKey: eventName)
                } else {
                    hookSpec[eventName] = filtered
                }
            }

            let hasRemainingEvents = hookSpec.keys.contains { $0 != "enabled" }
            if hasRemainingEvents {
                result[hookName] = hookSpec
            } else if !changedThisSpec && hookName != managedHookKey {
                result[hookName] = rawHookSpec
            }
        }

        return result
    }

    private static func eventWasMutated(original: [Any], filtered: [Any]) -> Bool {
        for (lhs, rhs) in zip(original, filtered) {
            let lhsHooks = (lhs as? [String: Any])?["hooks"] as? [Any]
            let rhsHooks = (rhs as? [String: Any])?["hooks"] as? [Any]
            if lhsHooks?.count != rhsHooks?.count {
                return true
            }
        }
        return false
    }

    private static func sanitizeFlatHandlers(
        _ entries: [Any],
        removingCommand managedCommand: String?
    ) -> [[String: Any]] {
        entries.compactMap { item in
            guard let handler = item as? [String: Any] else { return nil }
            guard let command = handler["command"] as? String else { return handler }
            return isRemovableLegacyOrManagedCommand(command, managedCommand: managedCommand) ? nil : handler
        }
    }

    private static func sanitizeGroupedEntries(
        _ entries: [Any],
        removingCommand managedCommand: String?
    ) -> [[String: Any]] {
        entries.compactMap { item in
            guard var group = item as? [String: Any] else { return nil }
            let handlers = group["hooks"] as? [Any] ?? []
            let filteredHandlers = sanitizeFlatHandlers(handlers, removingCommand: managedCommand)
            guard !filteredHandlers.isEmpty else { return nil }
            group["hooks"] = filteredHandlers
            return group
        }
    }

    private static func eventHasManagedHandler(
        eventName: String,
        in hookSpec: [String: Any],
        managedCommand: String?
    ) -> Bool {
        guard let entries = hookSpec[eventName] as? [Any] else {
            return false
        }

        if eventName == "PreToolUse" || eventName == "PostToolUse" {
            return entries.contains { item in
                guard let group = item as? [String: Any],
                      let handlers = group["hooks"] as? [Any] else {
                    return false
                }
                return handlersContainManagedCommand(handlers, managedCommand: managedCommand)
            }
        }

        return handlersContainManagedCommand(entries, managedCommand: managedCommand)
    }

    private static func handlersContainManagedCommand(
        _ handlers: [Any],
        managedCommand: String?
    ) -> Bool {
        handlers.contains { item in
            guard let handler = item as? [String: Any],
                  let command = handler["command"] as? String else {
                return false
            }
            if let type = handler["type"] as? String, type != "command" {
                return false
            }
            return isOpenIslandManagedAntigravityCommand(command, managedCommand: managedCommand)
        }
    }

    private static func managedHandler(hookCommand: String, timeout: Int) -> [String: Any] {
        [
            "type": "command",
            "command": hookCommand,
            "timeout": timeout,
        ]
    }

    private static func loadRootObject(from data: Data?) throws -> [String: Any] {
        guard let data, !data.isEmpty else {
            return [:]
        }

        let object = try JSONSerialization.jsonObject(with: data)
        guard let rootObject = object as? [String: Any] else {
            throw AntigravityHookInstallerError.invalidHooksJSON
        }
        return rootObject
    }

    private static func serialize(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
    }

    private static func shellQuote(_ string: String) -> String {
        guard !string.isEmpty else { return "''" }
        return "'\(string.replacingOccurrences(of: "'", with: "'\\''"))'"
    }
}
