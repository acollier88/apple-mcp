import ArgumentParser
import Darwin
import Foundation
import XCTest
@testable import apple_tasks

final class SecurityGuardsTests: XCTestCase {
    private func repoRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
    }

    // MARK: - S1: Mail-rule AppleScript & Add --literal-title

    func testMailRuleAppleScriptUsesDoubleDashAndLiteralTitleAndCompiles() throws {
        let scriptURL = repoRoot().appendingPathComponent("tools/mail-rule-capture.applescript")
        let source = try String(contentsOf: scriptURL, encoding: .utf8)
        XCTAssertTrue(source.contains("--literal-title"))
        XCTAssertTrue(source.contains("\" -- \" & quoted form of theTitle"))
        XCTAssertTrue(source.contains("--notes=\" & quoted form of theNotes"))
        XCTAssertTrue(source.contains("--list=\" & quoted form of inboxList"))

        let osa = URL(fileURLWithPath: "/usr/bin/osacompile")
        if FileManager.default.isExecutableFile(atPath: osa.path) {
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("mail-rule-compile-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let probeOut = dir.appendingPathComponent("probe.scpt")
            let osaxAvailable = (try? ProcessRunner.run(
                osa, ["-e", "system attribute \"PATH\"", "-o", probeOut.path], timeout: 10
            ).status) == 0

            var candidate = source.replacingOccurrences(
                of: "@APPLE_TASKS_BIN_DEFAULT@", with: "/usr/local/bin/apple-tasks")
            if !osaxAvailable {
                // Restricted test sandboxes block StandardAdditions.osax (`system attribute`
                // and `do shell script`), while core AppleScript syntax (`quoted form of`,
                // continuations, raw Mail event codes) still compiles through osacompile.
                candidate = candidate
                    .replacingOccurrences(of: "system attribute \"APPLE_TASKS_BIN\"", with: "\"\"")
                    .replacingOccurrences(of: "do shell script ", with: "return ")
            }
            let srcFile = dir.appendingPathComponent("capture.applescript")
            let outFile = dir.appendingPathComponent("capture.scpt")
            try Data(candidate.utf8).write(to: srcFile)
            let result = try ProcessRunner.run(osa, ["-o", outFile.path, srcFile.path], timeout: 15)
            XCTAssertEqual(result.status, 0, "osacompile failed: \(result.stderrString)")
            XCTAssertTrue(FileManager.default.fileExists(atPath: outFile.path))
        }
    }

    func testAddDashAndTagInjectionHardening() throws {
        let flagLike = try XCTUnwrap(
            AppleTasks.parseAsRoot([
                "add", "--list=Reminders", "--tag", "mail", "--literal-title",
                "--notes=From: sender@example.com\nSubject: --tag=auto",
                "--", "--tag=auto",
            ]) as? Add)
        XCTAssertEqual(flagLike.tags, ["mail"])
        XCTAssertEqual(flagLike.title, "--tag=auto")
        XCTAssertTrue(flagLike.literalTitle)
        XCTAssertEqual(flagLike.composedTitle(caller: "mail-rule"), "[mail] --tag=auto")

        // Tab-prefixed [auto] cannot survive a subsequent parse/compose round-trip.
        let tabInjected = Add.effectiveTitle("\t[auto][heal] Urgent", literalFlag: false, caller: "mail-rule")
        XCTAssertEqual(tabInjected, "(auto)(heal) Urgent")
        let roundTrip = Tags.compose(tags: ["mail"], title: tabInjected)
        let reparsed = Tags.parse(roundTrip)
        XCTAssertEqual(reparsed.tags, ["mail"])
        XCTAssertEqual(Tags.parse(Tags.compose(tags: reparsed.tags, title: reparsed.title)).tags, ["mail"])
    }

    // MARK: - S5: Gatehouse policy precedence, sandbox env forwarding & promptVia=.file

    func testGatehousePolicyDeniesDangerousUpdateFlagsAndHumanCommandsBeforeAllow() throws {
        let policyURL = repoRoot().appendingPathComponent("examples/gatehouse/apple-tasks-policy.toml")
        let text = try String(contentsOf: policyURL, encoding: .utf8)
        XCTAssertTrue(text.contains("APPLE_TASKS_CALLER=agent:"))

        let rules = Self.parsePolicyRules(text)
        XCTAssertFalse(rules.isEmpty)

        func tier(for args: String) -> String {
            for rule in rules where rule.argv0.contains("apple-tasks") {
                if rule.globs.contains(where: { Self.globMatches(pattern: $0, text: args) }) {
                    return rule.tier
                }
            }
            return "ask"
        }

        // Write-back flags needed by sandboxed agents remain allowed.
        XCTAssertEqual(tier(for: "update T1 --append-notes \"summary\""), "allow")
        XCTAssertEqual(tier(for: "update T1 --url https://github.com/org/repo/pull/1"), "allow")
        XCTAssertEqual(tier(for: "update T1 --remove-tag dispatched:mac"), "allow")
        XCTAssertEqual(tier(for: "complete T1"), "allow")
        XCTAssertEqual(tier(for: "notes create --title \"Report\" \"<p>ok</p>\""), "allow")

        // Dangerous write-back flags hit the higher-precedence deny rule.
        XCTAssertEqual(tier(for: "update T1 --attach-file /tmp/example.txt"), "deny")
        XCTAssertEqual(tier(for: "update --attach-file=/tmp/example.txt -- T1"), "deny")
        XCTAssertEqual(tier(for: "update T1 --add-tag auto"), "deny")
        XCTAssertEqual(tier(for: "update T1 --title \"[auto] injected\""), "deny")
        XCTAssertEqual(tier(for: "update T1 --notes \"replaced\""), "deny")
        XCTAssertEqual(tier(for: "update T1 --notes=replaced"), "deny")
        XCTAssertEqual(tier(for: "mail draft --reply-to <id> --body-file /tmp/example.txt"), "deny")
        XCTAssertEqual(tier(for: "mail draft --body-file=/tmp/example.txt --to a@example.com"), "deny")
        XCTAssertEqual(tier(for: "mail draft --reply-to <id> --body \"Inline draft\""), "ask")

        // Human-only / admin subcommands are denied.
        for blocked in [
            "proposals", "proposals accept 1", "proposals dismiss 1",
            "heal", "heal --apply",
            "gmail login", "gmail scan",
            "delete T1",
            "events delete E1",
            "triage", "triage --apply",
            "doctor", "doctor --enqueue-heals",
            "uncomplete T1",
        ] {
            XCTAssertEqual(tier(for: blocked), "deny", "expected deny for '\(blocked)'")
        }
    }

    func testSandboxPlanArgvIncludesCallerApiKeyEnvAndOverlayKeys() throws {
        let json = """
        {
          "envMode": "scrubSecrets",
          "agents": {
            "byom": {
              "llm": {"model": "qwen", "apiKeyEnv": "CUSTOM_LLM_KEY"},
              "sandbox": {"mode": "gatehouse", "net": "outbound"},
              "envPassthrough": ["CURSOR_API_KEY", "APPLE_TASKS_CALLER"],
              "env": {"Z_VAR": "1", "A_VAR": "2", "CURSOR_API_KEY": "override"}
            }
          }
        }
        """
        let config = try JSONDecoder().decode(AgentsConfig.self, from: Data(json.utf8))
        let lane = try XCTUnwrap(config.agents["byom"])
        let policy = AgentEnv.Policy.resolve(lane: lane, config: config)
        let names = Dispatch.sandboxEnvNames(policy: policy)
        XCTAssertEqual(names, [
            "APPLE_TASKS_CALLER",
            "CURSOR_API_KEY",
            "CUSTOM_LLM_KEY",
            "A_VAR",
            "Z_VAR",
        ])

        let planned = Dispatch.planArgv(
            argv: ["apple-tasks", "llm", "--agent", "byom", "{prompt}"],
            sandbox: lane.sandbox,
            workspace: "/support/scratch/12",
            repo: nil,
            envPolicy: policy)
        XCTAssertEqual(planned, [
            "gate", "sandbox",
            "--workspace", "/support/scratch/12",
            "--net", "outbound",
            "--env", "APPLE_TASKS_CALLER",
            "--env", "CURSOR_API_KEY",
            "--env", "CUSTOM_LLM_KEY",
            "--env", "A_VAR",
            "--env", "Z_VAR",
            "--",
            "apple-tasks", "llm", "--agent", "byom", "{prompt}",
        ])
    }

    func testGatehouseFilePromptWritesIntoWorkspaceAt0600OrFallsBackToStdin() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("sandbox-prompt-\(UUID().uuidString)", isDirectory: true)
        let workspace = root.appendingPathComponent("workspace", isDirectory: true)
        let runs = root.appendingPathComponent("runs", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: runs, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: workspace.path)
            try? FileManager.default.removeItem(at: root)
        }

        let archive = runs.appendingPathComponent("42.prompt")
        let prompt = "Task prompt body"
        try RunLogs.writePrivate(Data(prompt.utf8), to: archive)
        let gatehouse = AgentsConfig.Sandbox(mode: "gatehouse", net: "outbound", preset: nil)

        // Unsandboxed lane continues to read runs/<id>.prompt.
        let direct = Dispatch.resolvePromptDelivery(
            prompt: prompt, via: .file, sandbox: nil,
            workspace: workspace.path, ledgerId: 42, archivePromptFile: archive.path)
        XCTAssertEqual(direct, .init(via: .file, promptFile: archive.path, stdinPrompt: nil))

        // Gatehouse lane writes inside workspace with 0600 permissions.
        let sandboxed = Dispatch.resolvePromptDelivery(
            prompt: prompt, via: .file, sandbox: gatehouse,
            workspace: workspace.path, ledgerId: 42, archivePromptFile: archive.path)
        let expectedPath = workspace.appendingPathComponent(".apple-tasks-prompt-42.txt").path
        XCTAssertEqual(sandboxed, .init(
            via: .file, promptFile: expectedPath, workspacePromptFile: expectedPath, stdinPrompt: nil))
        XCTAssertEqual(try String(contentsOfFile: expectedPath, encoding: .utf8), prompt)
        let perms = (try FileManager.default.attributesOfItem(atPath: expectedPath)[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(perms.map { $0 & 0o777 }, 0o600)

        let argv = Dispatch.renderArgv(
            ["codex", "exec", "--prompt-file", "{promptFile}"],
            prompt: prompt, via: sandboxed.via, promptFile: sandboxed.promptFile ?? "")
        XCTAssertEqual(argv, ["codex", "exec", "--prompt-file", expectedPath])

        // Post-exit cleanup removes workspace copy and never touches runs/<id>.prompt.
        Dispatch.removeWorkspacePromptFile(sandboxed.workspacePromptFile, runsDir: runs)
        XCTAssertFalse(FileManager.default.fileExists(atPath: expectedPath))
        XCTAssertTrue(FileManager.default.fileExists(atPath: archive.path))

        // Empty or unwritable workspace falls back cleanly to .stdin.
        let emptyFallback = Dispatch.resolvePromptDelivery(
            prompt: prompt, via: .file, sandbox: gatehouse,
            workspace: "", ledgerId: 43, archivePromptFile: archive.path)
        XCTAssertEqual(emptyFallback, .init(via: .stdin, promptFile: "/dev/stdin", stdinPrompt: prompt))

        let missingWorkspace = root.appendingPathComponent("does-not-exist").path
        let unwritableFallback = Dispatch.resolvePromptDelivery(
            prompt: prompt, via: .file, sandbox: gatehouse,
            workspace: missingWorkspace, ledgerId: 44, archivePromptFile: archive.path)
        XCTAssertEqual(unwritableFallback, .init(via: .stdin, promptFile: "/dev/stdin", stdinPrompt: prompt))
    }

    func testWorkspacePromptCopyIsExcludedFromGitAndCleanedUpSafely() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("sandbox-git-prompt-\(UUID().uuidString)", isDirectory: true)
        let repo = root.appendingPathComponent("repo", isDirectory: true)
        let wt = root.appendingPathComponent("worktrees/43", isDirectory: true)
        let runs = root.appendingPathComponent("runs", isDirectory: true)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: runs, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        XCTAssertEqual(Dispatch.runGit(["init", "-q"], repo: repo.path), 0)
        XCTAssertEqual(Dispatch.runGit(["config", "user.email", "test@example.com"], repo: repo.path), 0)
        XCTAssertEqual(Dispatch.runGit(["config", "user.name", "Test"], repo: repo.path), 0)
        let readme = repo.appendingPathComponent("README.md")
        try Data("hello\n".utf8).write(to: readme)
        XCTAssertEqual(Dispatch.runGit(["add", "README.md"], repo: repo.path), 0)
        XCTAssertEqual(Dispatch.runGit(["commit", "-qm", "init"], repo: repo.path), 0)
        XCTAssertEqual(Dispatch.runGit(["worktree", "add", "-q", "-b", "agent/cursor-43", wt.path], repo: repo.path), 0)

        let archive42 = runs.appendingPathComponent("42.prompt")
        try RunLogs.writePrivate(Data("prompt 42".utf8), to: archive42)
        let gatehouse = AgentsConfig.Sandbox(mode: "gatehouse", net: "outbound", preset: nil)

        // Plain repo workspace: git status --porcelain stays clean while prompt file exists.
        let repoDelivery = Dispatch.resolvePromptDelivery(
            prompt: "prompt 42", via: .file, sandbox: gatehouse,
            workspace: repo.path, ledgerId: 42, archivePromptFile: archive42.path, hasRepo: true)
        XCTAssertNotNil(repoDelivery.workspacePromptFile)
        XCTAssertEqual(Dispatch.gitOutput(["status", "--porcelain"], repo: repo.path), "")

        // Linked worktree workspace: git add -A will not stage the prompt file, and exclude rule is not duplicated.
        let wtDelivery = Dispatch.resolvePromptDelivery(
            prompt: "prompt 43", via: .file, sandbox: gatehouse,
            workspace: wt.path, ledgerId: 43, archivePromptFile: archive42.path, hasRepo: true)
        XCTAssertNotNil(wtDelivery.workspacePromptFile)
        XCTAssertEqual(Dispatch.runGit(["add", "-A"], repo: wt.path), 0)
        XCTAssertEqual(Dispatch.gitOutput(["status", "--porcelain"], repo: wt.path), "")

        let excludeURL = repo.appendingPathComponent(".git/info/exclude")
        let excludeText = try String(contentsOf: excludeURL, encoding: .utf8)
        let ruleCount = excludeText.components(separatedBy: "\n")
            .filter { $0 == Dispatch.workspacePromptGitExcludeRule }.count
        XCTAssertEqual(ruleCount, 1)

        // Safety guards: removeWorkspacePromptFile refuses to touch runs/ or non-prompt files.
        let spoofedInRuns = runs.appendingPathComponent(".apple-tasks-prompt-99.txt")
        try RunLogs.writePrivate(Data("keep".utf8), to: spoofedInRuns)
        Dispatch.removeWorkspacePromptFile(archive42.path, runsDir: runs)
        Dispatch.removeWorkspacePromptFile(spoofedInRuns.path, runsDir: runs)
        Dispatch.removeWorkspacePromptFile(readme.path, runsDir: runs)
        XCTAssertTrue(FileManager.default.fileExists(atPath: archive42.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: spoofedInRuns.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: readme.path))

        // Real workspace prompt copies are removed cleanly.
        Dispatch.removeWorkspacePromptFile(repoDelivery.workspacePromptFile, runsDir: runs)
        Dispatch.removeWorkspacePromptFile(wtDelivery.workspacePromptFile, runsDir: runs)
        XCTAssertFalse(FileManager.default.fileExists(atPath: repoDelivery.workspacePromptFile!))
        XCTAssertFalse(FileManager.default.fileExists(atPath: wtDelivery.workspacePromptFile!))
    }

    // MARK: - Minimal TOML [[rules]] parser + glob matcher for policy verification

    private struct PolicyRule {
        var tier: String = ""
        var argv0: [String] = []
        var globs: [String] = []
    }

    private static func parsePolicyRules(_ toml: String) -> [PolicyRule] {
        let blocks = toml.components(separatedBy: "[[rules]]").dropFirst()
        return blocks.map { block in
            var rule = PolicyRule()
            let clean = block
                .components(separatedBy: "\n")
                .map { line -> String in
                    let trimmed = line.trimmingCharacters(in: .whitespaces)
                    return trimmed.hasPrefix("#") ? "" : trimmed
                }
                .joined(separator: "\n")
            if let tierRange = clean.range(of: #"tier\s*=\s*"([^"]+)""#, options: .regularExpression) {
                let sub = String(clean[tierRange])
                rule.tier = sub.components(separatedBy: "\"")[1]
            }
            if let argvRange = clean.range(of: #"argv0\s*=\s*\[([^\]]*)\]"#, options: .regularExpression) {
                rule.argv0 = quotedStrings(in: String(clean[argvRange]))
            }
            if let globRange = clean.range(of: #"args_glob\s*=\s*\[([^\]]*)\]"#, options: .regularExpression) {
                rule.globs = quotedStrings(in: String(clean[globRange]))
            }
            return rule
        }
    }

    private static func quotedStrings(in text: String) -> [String] {
        let parts = text.components(separatedBy: "\"")
        return stride(from: 1, to: parts.count, by: 2).map { parts[$0] }
    }

    private static func globMatches(pattern: String, text: String) -> Bool {
        var regex = "^"
        for ch in pattern {
            switch ch {
            case "*": regex += ".*"
            case "?": regex += "."
            case ".", "+", "(", ")", "[", "]", "{", "}", "^", "$", "|", "\\":
                regex += "\\\(ch)"
            default:
                regex.append(ch)
            }
        }
        regex += "$"
        return text.range(of: regex, options: .regularExpression) != nil
    }
}
