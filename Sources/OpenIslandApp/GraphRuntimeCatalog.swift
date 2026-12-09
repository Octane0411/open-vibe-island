import Foundation
import OpenIslandCore

enum GraphRuntimeProviderKind:
    String,
    Codable,
    CaseIterable,
    Identifiable,
    Sendable
{
    case localProcess = "local_process"
    case ollama
    case qwenCode = "qwen_code"
    case geminiCLI = "gemini_cli"
    case openCode = "open_code"
    case openAICompatible = "openai_compatible"
    case minimax
    case custom

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .localProcess: "Local Process"
        case .ollama: "Ollama"
        case .qwenCode: "Qwen Code"
        case .geminiCLI: "Gemini CLI"
        case .openCode: "OpenCode"
        case .openAICompatible: "OpenAI-Compatible Endpoint"
        case .minimax: "MiniMax"
        case .custom: "Custom Runtime"
        }
    }
}

enum GraphRuntimeTransport:
    String,
    Codable,
    CaseIterable,
    Sendable
{
    case localProcess = "local_process"
    case openAICompatible = "openai_compatible"
}

enum GraphRuntimeInputModality: String, Codable, Sendable {
    case text
    case image
    case video
}

enum GraphRuntimeThinkingMode: String, Codable, Sendable {
    case adaptive
    case disabled
    case alwaysOn = "always_on"
}

enum GraphRuntimeReasoningEffort: String, Codable, Sendable {
    case low
    case medium
    case high
    case xhigh
    case max
}

struct GraphRuntimeTokenPricing:
    Equatable,
    Codable,
    Sendable
{
    let input: Double
    let output: Double
    let cacheRead: Double
    let cacheWrite: Double?
}

struct GraphRuntimeModel:
    Identifiable,
    Equatable,
    Codable,
    Sendable
{
    let id: String
    let name: String
    let providerID: GraphRuntimeProviderKind
    let contextWindow: Int?
    let maxOutputTokens: Int?
    let pricingUSDPerMillionTokens: GraphRuntimeTokenPricing?
    let inputModalities: [GraphRuntimeInputModality]
    let thinking: [GraphRuntimeThinkingMode]
    let thinkingAlwaysOn: Bool?
    let reasoningEfforts: [GraphRuntimeReasoningEffort]
    let reasoningEffortDefault: GraphRuntimeReasoningEffort?
    let serviceTierSupported: Bool?
    let details: String?

    init(
        id: String,
        name: String,
        providerID: GraphRuntimeProviderKind,
        contextWindow: Int? = nil,
        maxOutputTokens: Int? = nil,
        pricingUSDPerMillionTokens: GraphRuntimeTokenPricing? = nil,
        inputModalities: [GraphRuntimeInputModality] = [],
        thinking: [GraphRuntimeThinkingMode] = [],
        thinkingAlwaysOn: Bool? = nil,
        reasoningEfforts: [GraphRuntimeReasoningEffort] = [],
        reasoningEffortDefault: GraphRuntimeReasoningEffort? = nil,
        serviceTierSupported: Bool? = nil,
        details: String? = nil
    ) {
        self.id = id
        self.name = name
        self.providerID = providerID
        self.contextWindow = contextWindow
        self.maxOutputTokens = maxOutputTokens
        self.pricingUSDPerMillionTokens =
            pricingUSDPerMillionTokens
        self.inputModalities = inputModalities
        self.thinking = thinking
        self.thinkingAlwaysOn = thinkingAlwaysOn
        self.reasoningEfforts = reasoningEfforts
        self.reasoningEffortDefault = reasoningEffortDefault
        self.serviceTierSupported = serviceTierSupported
        self.details = details
    }
}

struct GraphRuntimeAgentProfile:
    Identifiable,
    Equatable,
    Codable,
    Sendable
{
    let id: String
    let name: String
    let providerID: GraphRuntimeProviderKind
    let executable: String?
    let details: String?
}

struct GraphRuntimeRegionalEndpoint:
    Equatable,
    Codable,
    Sendable
{
    let region: String
    let openAIBaseURL: String
    let anthropicBaseURL: String
    let docsRoot: String
}

struct GraphRuntimeProvider:
    Identifiable,
    Equatable,
    Codable,
    Sendable
{
    let id: GraphRuntimeProviderKind
    let transport: GraphRuntimeTransport
    let endpoint: String?
    let regionalEndpoints: [GraphRuntimeRegionalEndpoint]
    let adapterKind: String
    let operation: String
    let requiredCapabilities: [String]
    let executableNames: [String]
    let supportsModelDiscovery: Bool
    let supportsAgentProfiles: Bool

    var displayName: String { id.displayName }

    init(
        id: GraphRuntimeProviderKind,
        transport: GraphRuntimeTransport,
        endpoint: String?,
        regionalEndpoints: [GraphRuntimeRegionalEndpoint] = [],
        adapterKind: String,
        operation: String,
        requiredCapabilities: [String],
        executableNames: [String],
        supportsModelDiscovery: Bool,
        supportsAgentProfiles: Bool
    ) {
        self.id = id
        self.transport = transport
        self.endpoint = endpoint
        self.regionalEndpoints = regionalEndpoints
        self.adapterKind = adapterKind
        self.operation = operation
        self.requiredCapabilities = requiredCapabilities
        self.executableNames = executableNames
        self.supportsModelDiscovery = supportsModelDiscovery
        self.supportsAgentProfiles = supportsAgentProfiles
    }
}

struct GraphRuntimeCatalogSnapshot:
    Equatable,
    Sendable
{
    var providers: [GraphRuntimeProvider]
    var models: [GraphRuntimeModel]
    var agents: [GraphRuntimeAgentProfile]
    var diagnostics: [String]

    static let empty = GraphRuntimeCatalogSnapshot(
        providers: [],
        models: [],
        agents: [],
        diagnostics: []
    )

    func provider(
        _ id: GraphRuntimeProviderKind
    ) -> GraphRuntimeProvider? {
        providers.first { $0.id == id }
    }

    func models(
        for providerID: GraphRuntimeProviderKind
    ) -> [GraphRuntimeModel] {
        if providerID == .minimax {
            return GraphRuntimeCatalogDiscovery.minimaxModels
        }

        return models
            .filter { $0.providerID == providerID }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func agents(
        for providerID: GraphRuntimeProviderKind
    ) -> [GraphRuntimeAgentProfile] {
        agents
            .filter { $0.providerID == providerID }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}

struct GraphRuntimeNodeBinding: Equatable, Sendable {
    let specification: GraphImmutableExecutionSpecification
    let executorKind: GraphDefinitionExecutorKind
    let requiredCapabilities: [String]
    let environmentAllowlist: [String]
}

enum GraphRuntimeNodeBindingFactory {
    static func make(
        provider: GraphRuntimeProvider,
        model: String,
        agentProfileID: String,
        catalog: GraphRuntimeCatalogSnapshot
    ) throws -> GraphRuntimeNodeBinding {
        switch provider.transport {
        case .localProcess:
            if provider.id == .localProcess {
                return GraphRuntimeNodeBinding(
                    specification: try GraphLocalProcessSpecification(
                        executable: "/usr/bin/true"
                    ).immutableSpecification(),
                    executorKind: .supervisedLocalProcess,
                    requiredCapabilities: provider.requiredCapabilities,
                    environmentAllowlist: []
                )
            }

            guard let agent = catalog.agents.first(where: {
                $0.id == agentProfileID && $0.providerID == provider.id
            }),
            let executable = agent.executable else {
                return GraphRuntimeNodeBinding(
                    specification: GraphImmutableExecutionSpecification(
                        adapterKind: "generic_agent",
                        operation: "unbound",
                        parameters: [
                            "provider": .string(provider.id.rawValue),
                            "model": .string(model),
                            "agentProfile": .string(agentProfileID),
                        ]
                    ),
                    executorKind: .unboundAgent,
                    requiredCapabilities: provider.requiredCapabilities,
                    environmentAllowlist: []
                )
            }

            let process = GraphLocalProcessSpecification(
                executable: executable,
                arguments: [],
                workingDirectory: ".",
                inheritedEnvironment: .allowlisted,
                stdin: .nullDevice
            )

            return GraphRuntimeNodeBinding(
                specification: try process.immutableSpecification(),
                executorKind: .supervisedLocalProcess,
                requiredCapabilities: provider.requiredCapabilities,
                environmentAllowlist: defaultEnvironmentAllowlist(
                    for: provider.id
                )
            )

        case .openAICompatible:
            let model = provider.id == .minimax && model.isEmpty
                ? GraphRuntimeCatalogDiscovery.minimaxDefaultModel
                : model
            var parameters: [String: GraphJSONValue] = [
                "provider": .string(provider.id.rawValue),
                "model": .string(model),
            ]

            if let endpoint = provider.endpoint {
                parameters["endpoint"] = .string(endpoint)
            }

            return GraphRuntimeNodeBinding(
                specification: GraphImmutableExecutionSpecification(
                    adapterKind: provider.adapterKind,
                    operation: provider.operation,
                    parameters: parameters
                ),
                executorKind: .openAICompatible,
                requiredCapabilities: provider.requiredCapabilities,
                environmentAllowlist: []
            )
        }
    }

    private static func defaultEnvironmentAllowlist(
        for provider: GraphRuntimeProviderKind
    ) -> [String] {
        switch provider {
        case .qwenCode:
            [
                "HOME",
                "PATH",
                "LANG",
                "LC_ALL",
                "TERM",
                "OLLAMA_HOST",
                "OPENAI_API_KEY",
                "OPENAI_BASE_URL",
                "GOOGLE_GENERATIVE_AI_API_KEY",
            ]
        case .geminiCLI:
            [
                "HOME",
                "PATH",
                "LANG",
                "LC_ALL",
                "TERM",
                "GEMINI_API_KEY",
                "GOOGLE_API_KEY",
                "GOOGLE_GENERATIVE_AI_API_KEY",
            ]
        case .openCode:
            [
                "HOME",
                "PATH",
                "LANG",
                "LC_ALL",
                "TERM",
                "OPENAI_API_KEY",
                "OPENAI_BASE_URL",
                "GOOGLE_GENERATIVE_AI_API_KEY",
                "ANTHROPIC_API_KEY",
            ]
        case .localProcess, .ollama, .openAICompatible, .minimax, .custom:
            []
        }
    }
}


protocol GraphRuntimeCatalogDiscovering: Sendable {
    func discover() async -> GraphRuntimeCatalogSnapshot
}

struct GraphRuntimeCatalogDiscovery:
    GraphRuntimeCatalogDiscovering,
    Sendable
{
    static let minimaxDefaultModel = "MiniMax-M3.1-Flash"

    /// Built-in MiniMax model metadata, in picker preference order.
    static let minimaxModels: [GraphRuntimeModel] = [
        GraphRuntimeModel(
            id: "minimax:MiniMax-M3.1-Flash",
            name: minimaxDefaultModel,
            providerID: .minimax,
            contextWindow: 1_000_000,
            maxOutputTokens: 524_288,
            pricingUSDPerMillionTokens: GraphRuntimeTokenPricing(
                input: 0.15,
                output: 0.6,
                cacheRead: 0.015,
                cacheWrite: nil
            ),
            inputModalities: [.text, .image, .video],
            thinking: [.adaptive],
            thinkingAlwaysOn: true,
            reasoningEfforts: [.low, .medium, .high, .xhigh, .max],
            reasoningEffortDefault: .max,
            serviceTierSupported: false
        ),
        GraphRuntimeModel(
            id: "minimax:MiniMax-M4",
            name: "MiniMax-M4",
            providerID: .minimax,
            contextWindow: 1_000_000,
            maxOutputTokens: 262_144,
            pricingUSDPerMillionTokens: GraphRuntimeTokenPricing(
                input: 0.80,
                output: 3.10,
                cacheRead: 0.05,
                cacheWrite: nil
            ),
            inputModalities: [.text, .image, .video],
            thinking: [.adaptive],
            thinkingAlwaysOn: true,
            reasoningEfforts: [.low, .medium, .high, .xhigh, .max],
            reasoningEffortDefault: .max,
            serviceTierSupported: false
        ),
        GraphRuntimeModel(
            id: "minimax:MiniMax-M3",
            name: "MiniMax-M3",
            providerID: .minimax,
            contextWindow: 1_000_000,
            pricingUSDPerMillionTokens: GraphRuntimeTokenPricing(
                input: 0.3,
                output: 1.2,
                cacheRead: 0.06,
                cacheWrite: nil
            ),
            inputModalities: [.text, .image, .video],
            thinking: [.adaptive, .disabled],
            thinkingAlwaysOn: false,
            serviceTierSupported: true,
            details: "Standard pricing up to 512k input tokens; above 512k: " +
                "$0.60 input, $2.40 output, $0.12 cache read per million tokens. " +
                "Priority pricing is 1.5 times standard."
        ),
    ]

    static let minimaxRegionalEndpoints = [
        GraphRuntimeRegionalEndpoint(
            region: "global_en",
            openAIBaseURL: "https://api.minimax.io/v1",
            anthropicBaseURL: "https://api.minimax.io/anthropic",
            docsRoot: "https://platform.minimax.io/docs"
        ),
        GraphRuntimeRegionalEndpoint(
            region: "cn_zh",
            openAIBaseURL: "https://api.minimaxi.com/v1",
            anthropicBaseURL: "https://api.minimaxi.com/anthropic",
            docsRoot: "https://platform.minimaxi.com/docs"
        ),
    ]

    var environment: [String: String]
    var isExecutableFile: @Sendable (String) -> Bool
    var session: URLSession

    init(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        isExecutableFile: @escaping @Sendable (String) -> Bool = {
            FileManager.default.isExecutableFile(atPath: $0)
        },
        session: URLSession = .shared
    ) {
        self.environment = environment
        self.isExecutableFile = isExecutableFile
        self.session = session
    }

    func discover() async -> GraphRuntimeCatalogSnapshot {
        let providers = Self.builtInProviders
        var models: [GraphRuntimeModel] = []
        var agents: [GraphRuntimeAgentProfile] = []
        var diagnostics: [String] = []

        for provider in providers {
            for executableName in provider.executableNames {
                if let path = resolveExecutable(executableName) {
                    agents.append(
                        GraphRuntimeAgentProfile(
                            id: "\(provider.id.rawValue):\(path)",
                            name: provider.displayName,
                            providerID: provider.id,
                            executable: path,
                            details: "Installed at \(path)"
                        )
                    )
                    break
                }
            }
        }

        do {
            models.append(contentsOf: try await discoverOllamaModels())
        } catch {
            diagnostics.append(
                "Ollama model discovery failed: \(error.localizedDescription)"
            )
        }

        models.append(contentsOf: Self.minimaxModels)

        return GraphRuntimeCatalogSnapshot(
            providers: providers,
            models: models,
            agents: agents,
            diagnostics: diagnostics.sorted()
        )
    }

    private func resolveExecutable(_ name: String) -> String? {
        let path = environment["PATH"] ?? ""
        for directory in path.split(separator: ":") {
            let candidate = URL(fileURLWithPath: String(directory))
                .appendingPathComponent(name)
                .path
            if isExecutableFile(candidate) {
                return candidate
            }
        }

        let commonDirectories = [
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "/usr/bin",
            "\(NSHomeDirectory())/.local/bin",
        ]

        for directory in commonDirectories {
            let candidate = URL(fileURLWithPath: directory)
                .appendingPathComponent(name)
                .path
            if isExecutableFile(candidate) {
                return candidate
            }
        }

        return nil
    }

    private func discoverOllamaModels() async throws
        -> [GraphRuntimeModel]
    {
        let url = URL(string: "http://127.0.0.1:11434/api/tags")!
        var request = URLRequest(url: url)
        request.timeoutInterval = 3

        let (data, response) = try await session.data(for: request)

        guard let http = response as? HTTPURLResponse,
              (200 ... 299).contains(http.statusCode)
        else {
            throw GraphRuntimeCatalogError.invalidOllamaResponse
        }

        let payload = try JSONDecoder().decode(
            OllamaTagsResponse.self,
            from: data
        )

        return payload.models.map {
            GraphRuntimeModel(
                id: "ollama:\($0.name)",
                name: $0.name,
                providerID: .ollama,
                details: $0.details?.parameterSize
            )
        }
    }

    static let builtInProviders: [GraphRuntimeProvider] = [
        GraphRuntimeProvider(
            id: .localProcess,
            transport: .localProcess,
            endpoint: nil,
            adapterKind: "local_process",
            operation: "execute",
            requiredCapabilities: ["local-process"],
            executableNames: [],
            supportsModelDiscovery: false,
            supportsAgentProfiles: false
        ),
        GraphRuntimeProvider(
            id: .ollama,
            transport: .openAICompatible,
            endpoint: "http://127.0.0.1:11434/v1",
            adapterKind: "openai_compatible",
            operation: "chat_completion",
            requiredCapabilities: ["agent", "model-inference"],
            executableNames: ["ollama"],
            supportsModelDiscovery: true,
            supportsAgentProfiles: false
        ),
        GraphRuntimeProvider(
            id: .qwenCode,
            transport: .localProcess,
            endpoint: nil,
            adapterKind: "local_process",
            operation: "execute",
            requiredCapabilities: [
                "agent",
                "local-process",
                "workspace-read",
                "workspace-write",
            ],
            executableNames: ["qwen"],
            supportsModelDiscovery: false,
            supportsAgentProfiles: true
        ),
        GraphRuntimeProvider(
            id: .geminiCLI,
            transport: .localProcess,
            endpoint: nil,
            adapterKind: "local_process",
            operation: "execute",
            requiredCapabilities: [
                "agent",
                "local-process",
                "workspace-read",
                "workspace-write",
            ],
            executableNames: ["gemini"],
            supportsModelDiscovery: false,
            supportsAgentProfiles: true
        ),
        GraphRuntimeProvider(
            id: .openCode,
            transport: .localProcess,
            endpoint: nil,
            adapterKind: "local_process",
            operation: "execute",
            requiredCapabilities: [
                "agent",
                "local-process",
                "workspace-read",
                "workspace-write",
            ],
            executableNames: ["opencode"],
            supportsModelDiscovery: false,
            supportsAgentProfiles: true
        ),
        GraphRuntimeProvider(
            id: .openAICompatible,
            transport: .openAICompatible,
            endpoint: nil,
            adapterKind: "openai_compatible",
            operation: "chat_completion",
            requiredCapabilities: ["agent", "model-inference"],
            executableNames: [],
            supportsModelDiscovery: true,
            supportsAgentProfiles: false
        ),
        GraphRuntimeProvider(
            id: .minimax,
            transport: .openAICompatible,
            endpoint: minimaxRegionalEndpoints.first?.openAIBaseURL,
            regionalEndpoints: minimaxRegionalEndpoints,
            adapterKind: "openai_compatible",
            operation: "chat_completion",
            requiredCapabilities: ["agent", "model-inference"],
            executableNames: [],
            supportsModelDiscovery: false,
            supportsAgentProfiles: false
        ),
        GraphRuntimeProvider(
            id: .custom,
            transport: .localProcess,
            endpoint: nil,
            adapterKind: "generic_agent",
            operation: "unbound",
            requiredCapabilities: ["agent"],
            executableNames: [],
            supportsModelDiscovery: false,
            supportsAgentProfiles: true
        ),
    ]
}

private struct OllamaTagsResponse: Decodable {
    let models: [OllamaModel]
}

private struct OllamaModel: Decodable {
    let name: String
    let details: OllamaModelDetails?
}

private struct OllamaModelDetails: Decodable {
    let parameterSize: String?

    enum CodingKeys: String, CodingKey {
        case parameterSize = "parameter_size"
    }
}

enum GraphRuntimeCatalogError: Error, LocalizedError {
    case invalidOllamaResponse

    var errorDescription: String? {
        switch self {
        case .invalidOllamaResponse:
            "Ollama returned an invalid model-list response."
        }
    }
}
