import ArgumentParser
import Foundation

// DIY / bring-your-own model (IDEAS #51): a dumb bridge from a prompt to any
// OpenAI-compatible chat-completions endpoint (ollama, LM Studio, llama.cpp,
// vLLM, LiteLLM, OpenRouter, …). No tools, no state — it prints the model's
// reply and exits. That makes it a drop-in agents.json command for
// classifier seats (triage) and generate-only dispatch lanes.

struct LlmCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "llm",
        abstract: """
        Send one prompt to an OpenAI-compatible endpoint and print the reply. \
        Profiles live in ~/.config/apple-tasks/llm.json; flags override. \
        Plain completion only — no tool use, no conversation state.
        """
    )

    @Option(name: [.customShort("p"), .customLong("prompt")],
            help: "The prompt. Omit to read it from stdin.")
    var prompt: String?

    @Option(help: "Agent tag from agents.json whose \"llm\" block is the profile — how BYOM dispatch lanes invoke this. Wins over --profile.")
    var agent: String?

    @Option(help: "Profile name from llm.json (default: the file's \"default\", else flags only).")
    var profile: String?

    @Option(help: "Endpoint base URL, e.g. http://mini.local:11434/v1 ('/chat/completions' appended if missing).")
    var endpoint: String?

    @Option(help: "Model name as the endpoint knows it.")
    var model: String?

    @Option(name: .customLong("api-key-env"), help: "Environment variable holding the API key.")
    var apiKeyEnv: String?

    @Option(help: "System prompt.")
    var system: String?

    @Option(name: .customLong("max-tokens"), help: "Completion token cap (default: endpoint's default).")
    var maxTokens: Int?

    @Option(help: "Sampling temperature (default: endpoint's default).")
    var temperature: Double?

    @Option(name: .customLong("timeout"), help: "Request timeout in seconds (default 120).")
    var timeoutSeconds: Double = 120

    struct Profile: Codable {
        var endpoint: String?
        var model: String?
        /// Literal key. Prefer apiKeyEnv or Keychain; if you inline one, keep llm.json chmod 600.
        var apiKey: String?
        /// Name of an environment variable holding the key (wins over Keychain and apiKey).
        var apiKeyEnv: String?
        /// Keychain item name. Defaults to `llm.<profile>.apiKey` when the profile name is known.
        var apiKeyKeychain: String?
        var system: String?
        var maxTokens: Int?
        var temperature: Double?
    }

    struct ConfigFile: Codable {
        /// Profile used when --profile is not passed.
        var `default`: String?
        var profiles: [String: Profile]
    }

    static var configURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/apple-tasks/llm.json")
    }

    struct EndpointOrigin: Equatable, Sendable {
        let scheme: String
        let host: String
        let port: Int
    }

    struct ResolvedRequest: Equatable, Sendable {
        let url: URL
        let model: String
        let apiKey: String?
        let system: String?
        let maxTokens: Int?
        let temperature: Double?
    }

    /// Automated callers (`agent:*` and `mcp`) may invoke configured BYOM lanes
    /// (`--agent <tag>`), never arbitrary `--endpoint` or `--api-key-env` flags.
    static func automatedOverrideRefusal(
        caller: String?,
        endpoint: String?,
        apiKeyEnv: String?
    ) -> String? {
        guard CallerGuard.isAutomated(caller), let caller else { return nil }
        var flags: [String] = []
        if endpoint != nil { flags.append("--endpoint") }
        if apiKeyEnv != nil { flags.append("--api-key-env") }
        guard !flags.isEmpty else { return nil }
        return "llm \(flags.joined(separator: " / ")) is for the human user, not automated callers "
            + "(APPLE_TASKS_CALLER=\(caller)); configure profiles in llm.json or agents.json"
    }

    static func enforceAutomatedOverrides(
        caller: String?,
        endpoint: String?,
        apiKeyEnv: String?,
        auditDB: AuditDB = .shared
    ) throws {
        guard let refusal = automatedOverrideRefusal(
            caller: caller, endpoint: endpoint, apiKeyEnv: apiKeyEnv
        ) else { return }
        var flags: [String] = []
        if endpoint != nil { flags.append("--endpoint") }
        if apiKeyEnv != nil { flags.append("--api-key-env") }
        auditDB.record(
            command: "llm",
            detail: flags.joined(separator: " "),
            result: "refused",
            error: refusal
        )
        throw AppleTasksError.invalidInput(refusal)
    }

    /// Parses `endpointRaw` as an `http` or `https` URL with a non-empty host
    /// and appends `/chat/completions` when absent.
    static func validatedEndpointURL(_ endpointRaw: String) throws -> URL {
        let trimmed = endpointRaw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, var components = URLComponents(string: trimmed) else {
            throw AppleTasksError.invalidInput("bad endpoint URL: \(endpointRaw)")
        }
        guard let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            throw AppleTasksError.invalidInput(
                "endpoint URL must use http or https: \(endpointRaw)")
        }
        guard let host = components.host, !host.isEmpty else {
            throw AppleTasksError.invalidInput(
                "endpoint URL must include a non-empty host: \(endpointRaw)")
        }
        guard components.user == nil, components.password == nil else {
            throw AppleTasksError.invalidInput(
                "endpoint URL must not include user credentials: \(endpointRaw)")
        }
        guard components.fragment == nil else {
            throw AppleTasksError.invalidInput(
                "endpoint URL must not include a fragment: \(endpointRaw)")
        }
        if let port = components.port, !(1...65535).contains(port) {
            throw AppleTasksError.invalidInput("bad endpoint port in URL: \(endpointRaw)")
        }
        var path = components.path
        if path.hasSuffix("/") {
            path = String(path.dropLast())
        }
        if !path.hasSuffix("/chat/completions") {
            path += "/chat/completions"
        }
        components.path = path
        guard let url = components.url, let finalHost = url.host, !finalHost.isEmpty else {
            throw AppleTasksError.invalidInput("bad endpoint URL: \(endpointRaw)")
        }
        return url
    }

    static func origin(of url: URL) -> EndpointOrigin? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host?.lowercased(), !host.isEmpty else {
            return nil
        }
        let defaultPort = scheme == "https" ? 443 : 80
        return EndpointOrigin(scheme: scheme, host: host, port: components.port ?? defaultPort)
    }

    /// Pure request resolution: enforces caller policy, prevents cross-origin
    /// credential exfiltration on `--endpoint` overrides, validates URLs, and
    /// resolves the API key.
    static func resolveRequest(
        base: Profile,
        profileName: String?,
        explicitProfileOrAgent: Bool = false,
        endpointOverride: String? = nil,
        modelOverride: String? = nil,
        apiKeyEnvOverride: String? = nil,
        systemOverride: String? = nil,
        maxTokensOverride: Int? = nil,
        temperatureOverride: Double? = nil,
        caller: String? = CallerGuard.currentCaller,
        env: [String: String] = ProcessInfo.processInfo.environment,
        secretStore: SecretStore = Secrets.store,
        auditDB: AuditDB = .shared
    ) throws -> ResolvedRequest {
        try enforceAutomatedOverrides(
            caller: caller,
            endpoint: endpointOverride,
            apiKeyEnv: apiKeyEnvOverride,
            auditDB: auditDB
        )

        let keychainItem = base.apiKeyKeychain ?? profileName.map { Secrets.llmApiKey(profile: $0) }
        let keychainValue: String? = keychainItem.flatMap { name in
            guard let value = try? secretStore.get(name), !value.isEmpty else { return nil }
            return value
        }
        let hasProfileCredentials =
            !(base.apiKey ?? "").isEmpty
            || !(base.apiKeyKeychain ?? "").isEmpty
            || !(base.apiKeyEnv ?? "").isEmpty
            || keychainValue != nil

        let url: URL
        if let endpointOverride {
            let overrideURL = try validatedEndpointURL(endpointOverride)
            if explicitProfileOrAgent {
                throw AppleTasksError.invalidInput(
                    "cannot combine --endpoint with --profile or --agent; configure the endpoint in the profile")
            }
            let baseOrigin: EndpointOrigin?
            if let baseEndpoint = base.endpoint {
                baseOrigin = try origin(of: validatedEndpointURL(baseEndpoint))
            } else {
                baseOrigin = nil
            }
            let overrideOrigin = origin(of: overrideURL)
            if baseOrigin != overrideOrigin && (hasProfileCredentials || profileName != nil) {
                throw AppleTasksError.invalidInput(
                    "--endpoint override changes origin from profile '\(profileName ?? "config")' "
                    + "while profile or Keychain credentials are present; configure a separate profile instead")
            }
            url = overrideURL
        } else if let baseEndpoint = base.endpoint {
            url = try validatedEndpointURL(baseEndpoint)
        } else {
            throw AppleTasksError.invalidInput("""
            no endpoint — pass --endpoint or create \(Self.configURL.path), e.g. \
            {"default": "local", "profiles": {"local": {"endpoint": \
            "http://localhost:11434/v1", "model": "qwen3", "apiKeyEnv": "MY_LLM_KEY"}}}
            """)
        }

        guard let resolvedModel = modelOverride ?? base.model, !resolvedModel.isEmpty else {
            throw AppleTasksError.invalidInput("no model — pass --model or set it in the profile")
        }

        let envName = apiKeyEnvOverride ?? base.apiKeyEnv
        let key: String?
        if let envName, !envName.isEmpty, let value = env[envName], !value.isEmpty {
            key = value
        } else if let keychainValue {
            key = keychainValue
        } else if let plaintext = base.apiKey, !plaintext.isEmpty {
            key = plaintext
        } else if let envName, !envName.isEmpty {
            let alt = keychainItem ?? Secrets.llmApiKey(profile: profileName ?? "<profile>")
            throw AppleTasksError.invalidInput(
                "api key env var '\(envName)' is unset; alternatively apple-tasks secret set \(alt)")
        } else {
            key = nil
        }

        return ResolvedRequest(
            url: url,
            model: resolvedModel,
            apiKey: key,
            system: systemOverride ?? base.system,
            maxTokens: maxTokensOverride ?? base.maxTokens,
            temperature: temperatureOverride ?? base.temperature
        )
    }

    func run() async throws {
        try Self.enforceAutomatedOverrides(
            caller: CallerGuard.currentCaller,
            endpoint: endpoint,
            apiKeyEnv: apiKeyEnv
        )

        var base = Profile()
        /// `--agent` tag, `--profile`, or llm.json `default` — names the default Keychain item.
        var profileName: String?
        if let agent {
            let config = try AgentsConfig.load()
            guard let lane = config.agents[agent.lowercased()], let llm = lane.llm else {
                throw AppleTasksError.invalidInput(
                    "no agent '\(agent)' with an \"llm\" block in \(AgentsConfig.url.path)")
            }
            base = llm
            profileName = agent.lowercased()
        } else if let data = try? Data(contentsOf: Self.configURL) {
            let file: ConfigFile
            do {
                file = try JSONDecoder().decode(ConfigFile.self, from: data)
            } catch {
                throw AppleTasksError.invalidInput("could not parse \(Self.configURL.path): \(error)")
            }
            if let name = profile ?? file.default {
                guard let found = file.profiles[name] else {
                    throw AppleTasksError.invalidInput(
                        "no '\(name)' profile in llm.json (have: \(file.profiles.keys.sorted().joined(separator: ", ")))")
                }
                base = found
                profileName = name
            }
        } else if let profile {
            throw AppleTasksError.invalidInput(
                "--profile \(profile) given but no config at \(Self.configURL.path)")
        }

        let resolved = try Self.resolveRequest(
            base: base,
            profileName: profileName,
            explicitProfileOrAgent: agent != nil || profile != nil,
            endpointOverride: endpoint,
            modelOverride: model,
            apiKeyEnvOverride: apiKeyEnv,
            systemOverride: system,
            maxTokensOverride: maxTokens,
            temperatureOverride: temperature
        )

        var promptText = prompt
        if promptText == nil {
            let data = FileHandle.standardInput.readDataToEndOfFile()
            promptText = String(data: data, encoding: .utf8)
        }
        guard let promptText, !promptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AppleTasksError.invalidInput("no prompt — pass -p or pipe it on stdin")
        }

        var messages: [[String: String]] = []
        if let system = resolved.system {
            messages.append(["role": "system", "content": system])
        }
        messages.append(["role": "user", "content": promptText])
        var payload: [String: Any] = ["model": resolved.model, "messages": messages, "stream": false]
        if let maxTokens = resolved.maxTokens { payload["max_tokens"] = maxTokens }
        if let temperature = resolved.temperature { payload["temperature"] = temperature }

        var request = URLRequest(url: resolved.url, timeoutInterval: timeoutSeconds)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let key = resolved.apiKey {
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            throw AppleTasksError.automationFailed(
                "\(resolved.url.host ?? "endpoint") returned \(status): \((String(data: data, encoding: .utf8) ?? "").prefix(300))")
        }
        struct Completion: Codable {
            struct Choice: Codable {
                struct Message: Codable { let content: String? }
                let message: Message
            }
            let choices: [Choice]
        }
        guard let completion = try? JSONDecoder().decode(Completion.self, from: data),
              let content = completion.choices.first?.message.content else {
            throw AppleTasksError.automationFailed(
                "unexpected response shape (not OpenAI-compatible?): \((String(data: data, encoding: .utf8) ?? "").prefix(300))")
        }
        print(content)
    }
}
