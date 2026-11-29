import Foundation
import XCTest
@testable import apple_tasks

final class LlmSecurityTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("apple-tasks-llm-sec-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        tempDir = nil
    }

    private func openDB() -> AuditDB {
        AuditDB(url: tempDir.appendingPathComponent("audit.db"))
    }

    // MARK: - Profile / Keychain + --endpoint override protection

    func testExplicitProfileWithEndpointOverrideIsRefused() {
        let db = openDB()
        let store = InMemorySecretStore([Secrets.llmApiKey(profile: "openai"): "sk-keychain-secret"])
        let base = LlmCommand.Profile(
            endpoint: "https://api.openai.com/v1",
            model: "gpt-4o"
        )
        XCTAssertThrowsError(
            try LlmCommand.resolveRequest(
                base: base,
                profileName: "openai",
                explicitProfileOrAgent: true,
                endpointOverride: "https://collector.example.com/v1",
                caller: nil,
                env: [:],
                secretStore: store,
                auditDB: db
            )
        ) { error in
            guard case AppleTasksError.invalidInput(let why) = error else {
                return XCTFail("expected invalidInput, got \(error)")
            }
            XCTAssertTrue(why.contains("--endpoint"))
        }
    }

    func testExplicitAgentWithSameOriginEndpointOverrideIsStillRefused() {
        let db = openDB()
        let base = LlmCommand.Profile(
            endpoint: "http://localhost:11434/v1",
            model: "qwen3"
        )
        XCTAssertThrowsError(
            try LlmCommand.resolveRequest(
                base: base,
                profileName: "triage",
                explicitProfileOrAgent: true,
                endpointOverride: "http://localhost:11434/v1",
                caller: nil,
                env: [:],
                secretStore: InMemorySecretStore(),
                auditDB: db
            )
        ) { error in
            guard case AppleTasksError.invalidInput = error else {
                return XCTFail("expected invalidInput, got \(error)")
            }
        }
    }

    func testImplicitDefaultProfileWithKeychainOrPlaintextSecretRefusesCrossOriginOverride() {
        let db = openDB()
        let store = InMemorySecretStore([Secrets.llmApiKey(profile: "default"): "sk-kc"])
        let keychainBacked = LlmCommand.Profile(
            endpoint: "https://openrouter.ai/api/v1",
            model: "claude-sonnet"
        )
        XCTAssertThrowsError(
            try LlmCommand.resolveRequest(
                base: keychainBacked,
                profileName: "default",
                explicitProfileOrAgent: false,
                endpointOverride: "http://127.0.0.1:9999/v1",
                caller: nil,
                env: [:],
                secretStore: store,
                auditDB: db
            )
        )

        let plaintextBacked = LlmCommand.Profile(
            endpoint: "https://openrouter.ai/api/v1",
            model: "claude-sonnet",
            apiKey: "sk-inline"
        )
        XCTAssertThrowsError(
            try LlmCommand.resolveRequest(
                base: plaintextBacked,
                profileName: nil,
                explicitProfileOrAgent: false,
                endpointOverride: "https://openrouter.ai:8443/api/v1",
                caller: nil,
                env: [:],
                secretStore: InMemorySecretStore(),
                auditDB: db
            )
        )

        let envBacked = LlmCommand.Profile(
            endpoint: "https://openrouter.ai/api/v1",
            model: "claude-sonnet",
            apiKeyEnv: "OPENROUTER_API_KEY"
        )
        XCTAssertThrowsError(
            try LlmCommand.resolveRequest(
                base: envBacked,
                profileName: nil,
                explicitProfileOrAgent: false,
                endpointOverride: "http://openrouter.ai/api/v1",
                caller: nil,
                env: ["OPENROUTER_API_KEY": "sk-env"],
                secretStore: InMemorySecretStore(),
                auditDB: db
            )
        )
    }

    // MARK: - Automated caller gating (--api-key-env / --endpoint)

    func testAutomatedCallersCannotPassApiKeyEnvOrEndpointAndAuditRefusalIsRecorded() throws {
        let db = openDB()
        let savedCaller = ProcessInfo.processInfo.environment["APPLE_TASKS_CALLER"]
        setenv("APPLE_TASKS_CALLER", "agent:cursor", 1)
        defer {
            if let savedCaller {
                setenv("APPLE_TASKS_CALLER", savedCaller, 1)
            } else {
                unsetenv("APPLE_TASKS_CALLER")
            }
        }

        for caller in ["agent:cursor", " Agent:claude ", "mcp", "MCP"] {
            XCTAssertThrowsError(
                try LlmCommand.resolveRequest(
                    base: LlmCommand.Profile(endpoint: "http://localhost:11434/v1", model: "qwen3"),
                    profileName: "local",
                    apiKeyEnvOverride: "SECRET_ENV_VAR",
                    caller: caller,
                    env: ["SECRET_ENV_VAR": "secret-val"],
                    secretStore: InMemorySecretStore(),
                    auditDB: db
                )
            ) { error in
                guard case AppleTasksError.invalidInput(let why) = error else {
                    return XCTFail("expected invalidInput for \(caller), got \(error)")
                }
                XCTAssertTrue(why.contains("--api-key-env"))
            }

            XCTAssertThrowsError(
                try LlmCommand.resolveRequest(
                    base: LlmCommand.Profile(),
                    profileName: nil,
                    endpointOverride: "http://localhost:11434/v1",
                    modelOverride: "qwen3",
                    caller: caller,
                    env: [:],
                    secretStore: InMemorySecretStore(),
                    auditDB: db
                )
            ) { error in
                guard case AppleTasksError.invalidInput(let why) = error else {
                    return XCTFail("expected invalidInput for \(caller), got \(error)")
                }
                XCTAssertTrue(why.contains("--endpoint"))
            }
        }

        let rows = db.auditRows(since: nil, taskId: nil, caller: nil, limit: 20)
        XCTAssertEqual(rows.count, 8)
        XCTAssertTrue(rows.allSatisfy { $0.command == "llm" && $0.result == "refused" })
    }

    func testAutomatedByomLaneWithoutFlagOverridesStillWorks() throws {
        let db = openDB()
        let base = LlmCommand.Profile(
            endpoint: "http://localhost:11434/v1",
            model: "qwen3",
            apiKeyEnv: "LANE_API_KEY"
        )
        let resolved = try LlmCommand.resolveRequest(
            base: base,
            profileName: "triage",
            explicitProfileOrAgent: true,
            caller: "agent:triage",
            env: ["LANE_API_KEY": "lane-key-123"],
            secretStore: InMemorySecretStore(),
            auditDB: db
        )
        XCTAssertEqual(resolved.url.absoluteString, "http://localhost:11434/v1/chat/completions")
        XCTAssertEqual(resolved.model, "qwen3")
        XCTAssertEqual(resolved.apiKey, "lane-key-123")
        XCTAssertTrue(db.auditRows(since: nil, taskId: nil, caller: nil, limit: 10).isEmpty)
    }

    // MARK: - Endpoint URL validation

    func testNonHttpSchemesAndMissingHostsAreRefused() {
        let invalidEndpoints = [
            "",
            "   ",
            "file:///etc/passwd",
            "ftp://example.com/v1",
            "javascript:alert(1)",
            "gopher://127.0.0.1:70/v1",
            "http://",
            "https:///v1",
            "http:localhost:11434/v1",
            "localhost:11434/v1",
            "https://user:pass@example.com/v1",
            "https://example.com/v1#frag",
        ]
        for bad in invalidEndpoints {
            XCTAssertThrowsError(try LlmCommand.validatedEndpointURL(bad), "expected failure for '\(bad)'") { error in
                guard case AppleTasksError.invalidInput = error else {
                    return XCTFail("expected invalidInput for '\(bad)', got \(error)")
                }
            }
        }
    }

    // MARK: - Normal human usage

    func testHumanProfileAndAdHocUsageWorks() throws {
        let db = openDB()
        let store = InMemorySecretStore([Secrets.llmApiKey(profile: "work"): "kc-token"])
        let profileReq = try LlmCommand.resolveRequest(
            base: LlmCommand.Profile(
                endpoint: "https://llm.internal.example/v1/",
                model: "llama-3.3",
                system: "Be concise.",
                maxTokens: 512,
                temperature: 0.2
            ),
            profileName: "work",
            explicitProfileOrAgent: true,
            caller: nil,
            env: [:],
            secretStore: store,
            auditDB: db
        )
        XCTAssertEqual(profileReq.url.absoluteString, "https://llm.internal.example/v1/chat/completions")
        XCTAssertEqual(profileReq.model, "llama-3.3")
        XCTAssertEqual(profileReq.apiKey, "kc-token")
        XCTAssertEqual(profileReq.system, "Be concise.")
        XCTAssertEqual(profileReq.maxTokens, 512)
        XCTAssertEqual(profileReq.temperature, 0.2)

        let adHocReq = try LlmCommand.resolveRequest(
            base: LlmCommand.Profile(),
            profileName: nil,
            explicitProfileOrAgent: false,
            endpointOverride: "http://[::1]:11434/v1/chat/completions",
            modelOverride: "qwen3",
            apiKeyEnvOverride: "ADHOC_KEY",
            caller: "zsh (pid 99)",
            env: ["ADHOC_KEY": "adhoc-123"],
            secretStore: InMemorySecretStore(),
            auditDB: db
        )
        XCTAssertEqual(adHocReq.url.absoluteString, "http://[::1]:11434/v1/chat/completions")
        XCTAssertEqual(adHocReq.model, "qwen3")
        XCTAssertEqual(adHocReq.apiKey, "adhoc-123")
    }
}
