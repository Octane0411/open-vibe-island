import Foundation
import OpenIslandCore

@main
struct OpenIslandHooksCLI {
    private static let interactiveClaudeHookTimeout: TimeInterval = 24 * 60 * 60
    private static let interactiveCodexHookTimeout =
        TimeInterval(CodexHookInstaller.managedInteractiveTimeout)

    private enum HookSource: String {
        case codex
        case claude
        case qoder
        case qwen
        case factory
        case droid
        case codebuddy
        case cursor
        case gemini
        case antigravity
        case kimi
        case grok
        case zcode
        case hermes

        var isClaudeFormat: Bool {
            switch self {
            case .claude, .qoder, .qwen, .factory, .droid, .codebuddy, .kimi, .zcode:
                return true
            case .codex, .cursor, .gemini, .antigravity, .grok, .hermes:
                return false
            }
        }
    }

    static func main() {
        do {
            let arguments = Array(CommandLine.arguments.dropFirst())
            let source = hookSource(arguments: arguments)
            let explicitAntigravityEvent = source == .antigravity
                ? antigravityEvent(arguments: arguments)
                : nil
            var wroteAntigravityOutput = false
            defer {
                if source == .antigravity, !wroteAntigravityOutput {
                    let fallbackOutput = explicitAntigravityEvent?.passThroughOutput ?? "{\"decision\":\"allow\"}\n"
                    FileHandle.standardOutput.write(Data(fallbackOutput.utf8))
                }
            }

            // Allow wrappers to delegate one child process away from Open Island without changing global hook installation.
            // 允许外部控制器只让当前子进程跳过 Open Island hook，不影响全局安装状态。
            if HookSkipConfiguration.shouldSkipHooks(environment: ProcessInfo.processInfo.environment) {
                return
            }

            let input = FileHandle.standardInput.readDataToEndOfFile()
            guard !input.isEmpty else {
                return
            }

            let sourceString = rawSourceString(arguments: arguments)
            let decoder = JSONDecoder()
            let client = BridgeCommandClient(socketURL: BridgeSocketLocation.currentURL())

            switch source {
            case .codex:
                var payload = try decoder
                    .decode(CodexHookPayload.self, from: input)
                    .withRuntimeContext(environment: ProcessInfo.processInfo.environment)
                payload.terminalApp = payload.terminalApp ?? HostAppResolver.hostAppName()

                let timeout = payload.hookEventName == .permissionRequest
                    ? interactiveCodexHookTimeout
                    : 45

                guard let response = try? client.send(.processCodexHook(payload), timeout: timeout) else {
                    logStderr("bridge unavailable for codex hook (\(payload.hookEventName.rawValue))")
                    return
                }

                if let output = try CodexHookOutputEncoder.standardOutput(for: response) {
                    FileHandle.standardOutput.write(output)
                }
            case .claude, .qoder, .qwen, .factory, .droid, .codebuddy, .kimi, .zcode:
                var payload = try decoder
                    .decode(ClaudeHookPayload.self, from: input)
                    .withRuntimeContext(environment: ProcessInfo.processInfo.environment)
                payload.terminalApp = payload.terminalApp ?? HostAppResolver.hostAppName()
                payload.hookSource = sourceString

                let timeout = payload.hookEventName == .permissionRequest
                    ? interactiveClaudeHookTimeout
                    : 45

                guard let response = try? client.send(.processClaudeHook(payload), timeout: timeout) else {
                    logStderr("bridge unavailable for claude hook (\(payload.hookEventName.rawValue))")
                    return
                }

                if let output = try ClaudeHookOutputEncoder.standardOutput(for: response) {
                    FileHandle.standardOutput.write(output)
                }
            case .cursor:
                let payload = try decoder.decode(CursorHookPayload.self, from: input)

                let timeout: TimeInterval = payload.isBlockingHook
                    ? Self.interactiveClaudeHookTimeout
                    : 45

                guard let response = try? client.send(.processCursorHook(payload), timeout: timeout) else {
                    return
                }

                if case let .cursorHookDirective(directive) = response {
                    let encoder = JSONEncoder()
                    let output = try encoder.encode(directive)
                    FileHandle.standardOutput.write(output)
                    FileHandle.standardOutput.write(Data("\n".utf8))
                }
            case .gemini:
                var payload = try decoder
                    .decode(GeminiHookPayload.self, from: input)
                    .withRuntimeContext(environment: ProcessInfo.processInfo.environment)
                payload.terminalApp = payload.terminalApp ?? HostAppResolver.hostAppName()

                _ = try? client.send(.processGeminiHook(payload), timeout: 45)
            case .antigravity:
                let environment = ProcessInfo.processInfo.environment
                let envBundleID = environment["__CFBundleIdentifier"]
                let bundleID = (envBundleID == AntigravityRuntime.desktopBundleIdentifier
                    || envBundleID == AntigravityRuntime.ideBundleIdentifier)
                    ? envBundleID
                    : HostAppResolver.hostAppBundleIdentifier()
                guard let decoded = try AntigravityHookPayload.decode(
                    from: input,
                    explicitEvent: explicitAntigravityEvent,
                    bundleIdentifier: bundleID,
                    environment: environment
                ) else {
                    return
                }
                // Always emit Antigravity's valid fail-open JSON response before/after
                // talking to the local bridge so Antigravity continues its default policy
                // without reporting a hook error.
                FileHandle.standardOutput.write(Data(decoded.event.passThroughOutput.utf8))
                wroteAntigravityOutput = true
                let enriched = decoded.withRuntimeContext(environment: environment)
                _ = try? client.send(.processAntigravityHook(enriched), timeout: 1.5)
            case .grok:
                var payload = try decoder
                    .decode(GrokHookPayload.self, from: input)
                    .withRuntimeContext(environment: ProcessInfo.processInfo.environment)
                payload.terminalApp = payload.terminalApp ?? HostAppResolver.hostAppName()

                // Client timeout slightly under managed hook timeout (45s) so
                // the hook can exit fail-open before Grok kills it.
                if (try? client.send(.processGrokHook(payload), timeout: 40)) == nil {
                    logStderr("bridge unavailable for grok hook (\(payload.hookEventName.rawValue))")
                }
            case .hermes:
                var payload = try decoder
                    .decode(HermesHookPayload.self, from: input)
                    .withRuntimeContext(environment: ProcessInfo.processInfo.environment)
                payload.terminalApp = payload.terminalApp ?? HostAppResolver.hostAppName()

                if ProcessInfo.processInfo.environment["OPEN_ISLAND_HOOK_DEBUG"] == "1" {
                    let data = try JSONEncoder().encode(payload)
                    FileHandle.standardError.write(data)
                    FileHandle.standardError.write(Data("\n".utf8))
                }

                // Fire-and-forget: Hermes shell hooks treat any stdout as a
                // directive response, so never write back (Gemini semantics).
                _ = try? client.send(.processHermesHook(payload), timeout: 45)
            }
        } catch {
            // Hooks should fail open so the CLI continues working even if the bridge is unavailable.
            logStderr("hook failed: \(error)")
        }
    }

    private static func logStderr(_ message: String) {
        guard let data = "[OpenIslandHooks] \(message)\n".data(using: .utf8) else { return }
        SafeFileDescriptorWriter.write(data)
    }

    private static func hookSource(arguments: [String]) -> HookSource {
        var index = 0
        while index < arguments.count {
            if arguments[index] == "--source", index + 1 < arguments.count {
                return HookSource(rawValue: arguments[index + 1]) ?? .codex
            }

            index += 1
        }

        return .codex
    }

    private static func antigravityEvent(arguments: [String]) -> AntigravityHookEvent? {
        var index = 0
        while index < arguments.count {
            if arguments[index] == "--event", index + 1 < arguments.count {
                return AntigravityHookEvent(rawValue: arguments[index + 1])
            }
            index += 1
        }
        return nil
    }

    private static func rawSourceString(arguments: [String]) -> String? {
        var index = 0
        while index < arguments.count {
            if arguments[index] == "--source", index + 1 < arguments.count {
                return arguments[index + 1]
            }

            index += 1
        }

        return nil
    }
}
