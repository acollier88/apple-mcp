import AppIntents
import Darwin
import Foundation

enum CLI {
    /// Absolute path to the apple-tasks binary. Order: env → path stamped at
    /// app build time (the `make install` copy) → ~/.local/bin → monorepo
    /// `.build` candidates → PATH.
    static var resolvedBinary: String {
        get throws {
            let candidates = binaryCandidates()
            for path in candidates {
                if FileManager.default.isExecutableFile(atPath: path) { return path }
            }
            let listed = candidates.isEmpty ? "(none)" : candidates.joined(separator: "\n  ")
            throw NSError(
                domain: "AgentTasks", code: 3,
                userInfo: [NSLocalizedDescriptionKey:
                    "apple-tasks binary not found. Tried:\n  \(listed)\n"
                    + "Install the CLI (`make install` in the repo) or set APPLE_TASKS_BIN."])
        }
    }

    /// Path shown in Settings (best effort; may not exist yet).
    static var displayBinaryPath: String {
        (try? resolvedBinary) ?? (binaryCandidates().first ?? "(unset)")
    }

    private static func binaryCandidates() -> [String] {
        var paths: [String] = []
        if let env = ProcessInfo.processInfo.environment["APPLE_TASKS_BIN"], !env.isEmpty {
            paths.append(env)
        }
        // Written by build.sh when installing the app (survives /Applications install).
        if let stamped = Bundle.main.url(forResource: "apple-tasks-bin", withExtension: "path"),
           let text = try? String(contentsOf: stamped, encoding: .utf8) {
            let path = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !path.isEmpty { paths.append(path) }
        }
        // `make install` default (#33) — same position as the HTTP bridge's
        // AppleTasksCLI.binary (env → ~/.local/bin → repo build → PATH).
        paths.append(FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".local/bin/apple-tasks").path)
        // Dev fallbacks only: a build dir changes under any `swift build`.
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Sources
            .deletingLastPathComponent() // AgentTasks
            .deletingLastPathComponent() // apps
            .deletingLastPathComponent() // repo root
        paths.append(repoRoot.appendingPathComponent("cli/.build/release/apple-tasks").path)
        paths.append(repoRoot.appendingPathComponent("cli/.build/out/Products/Release/apple-tasks").path)
        // PATH lookup last (launchd/login PATH may not include the build dir).
        if let which = which("apple-tasks") { paths.append(which) }
        // Deduplicate while preserving order.
        var seen = Set<String>()
        return paths.filter { seen.insert($0).inserted }
    }

    private static func which(_ name: String) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["which", name]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()
        guard (try? process.run()) != nil else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        let path = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (path?.isEmpty == false) ? path : nil
    }

    /// Default for App Intents. Console callers pass their own (often longer) values.
    static let defaultTimeout: TimeInterval = 30
    static let triageIntentTimeout: TimeInterval = 60
    static let statusIntentTimeout: TimeInterval = 120

    /// Option + value argv safe for values starting with `-` (#32).
    /// `swift-argument-parser` rejects `--flag -x` ("Missing value") and `--flag=`,
    /// so non-empty values use `--flag=value` and empty values keep `[flag, ""]`.
    static func opt(_ flag: String, _ value: String) -> [String] {
        value.isEmpty ? [flag, ""] : ["\(flag)=\(value)"]
    }

    /// Trailing positional arguments behind `--` so values starting with `-`
    /// are never parsed as options (#32). Must be placed last in `args`.
    static func positionals(_ values: String...) -> [String] {
        values.isEmpty ? [] : ["--"] + values
    }

    /// Shell out to apple-tasks. `timeout` kills a hung process (SIGTERM, then
    /// SIGKILL after one second). Default is 30 s — long enough for list/add,
    /// short enough that Siri cannot hang. Drain stdout/stderr on background
    /// queues before waiting so a chatty child cannot fill the pipe buffer and
    /// deadlock against `waitUntilExit`.
    static func run(_ args: [String], timeout: TimeInterval = defaultTimeout) throws -> String {
        let bin = try resolvedBinary
        let process = Process()
        process.executableURL = URL(fileURLWithPath: bin)
        process.arguments = args
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        do {
            try process.run()
        } catch {
            throw NSError(
                domain: "AgentTasks", code: 3,
                userInfo: [NSLocalizedDescriptionKey:
                    "Failed to launch \(bin): \(error.localizedDescription)"])
        }

        let stdoutBox = PipeDrain()
        let stderrBox = PipeDrain()
        let drains = DispatchGroup()
        drains.enter()
        DispatchQueue.global(qos: .utility).async {
            stdoutBox.data = stdout.fileHandleForReading.readDataToEndOfFile()
            drains.leave()
        }
        drains.enter()
        DispatchQueue.global(qos: .utility).async {
            stderrBox.data = stderr.fileHandleForReading.readDataToEndOfFile()
            drains.leave()
        }

        let finished = DispatchGroup()
        finished.enter()
        DispatchQueue.global(qos: .utility).async {
            process.waitUntilExit()
            finished.leave()
        }

        if finished.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            if finished.wait(timeout: .now() + 1) == .timedOut {
                kill(process.processIdentifier, SIGKILL)
                process.waitUntilExit()
            }
            // Grandchildren (agents spawned by `dispatch`) may still hold the
            // pipe's write end; don't let their lifetime extend the timeout.
            _ = drains.wait(timeout: .now() + 1)
            throw CLIError.timedOut(timeout)
        }
        drains.wait()

        guard process.terminationStatus == 0 else {
            let detail = String(data: stderrBox.data, encoding: .utf8) ?? ""
            throw NSError(domain: "AgentTasks", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: detail.trimmingCharacters(in: .whitespacesAndNewlines)])
        }
        return String(data: stdoutBox.data, encoding: .utf8) ?? ""
    }
}

/// Intents surface `errorDescription` as the Siri / Shortcuts dialog.
enum CLIError: LocalizedError {
    case timedOut(TimeInterval)

    var errorDescription: String? {
        switch self {
        case .timedOut(let seconds):
            return "Agent Tasks CLI timed out after \(Int(seconds)) s"
        }
    }
}

/// Thread-safe buffer for a pipe drain. Writes happen on a background queue;
/// the caller reads only after `DispatchGroup.wait`, which establishes happens-before.
private final class PipeDrain: @unchecked Sendable {
    private let lock = NSLock()
    private var _data = Data()
    var data: Data {
        get { lock.lock(); defer { lock.unlock() }; return _data }
        set { lock.lock(); _data = newValue; lock.unlock() }
    }
}

struct QueryAgentTasksIntent: AppIntent {
    static let title: LocalizedStringResource = "Check Agent Tasks"
    static let description = IntentDescription("Lists open agent tasks from Apple Reminders, optionally filtered by tag or list.")

    @Parameter(title: "Tag")
    var tag: String?

    @Parameter(title: "List")
    var list: String?

    static var parameterSummary: some ParameterSummary {
        Summary("Check open agent tasks") {
            \.$tag
            \.$list
        }
    }

    func perform() async throws -> some IntentResult & ProvidesDialog & ReturnsValue<String> {
        var args = ["list"] + CLI.opt("--status", "open")
        if let tag, !tag.isEmpty { args += CLI.opt("--tag", tag) }
        if let list, !list.isEmpty { args += CLI.opt("--list", list) }
        let json = try CLI.run(args, timeout: CLI.defaultTimeout)

        struct Task: Decodable {
            let title: String
            let list: String
            let tags: [String]
        }
        let tasks = (try? JSONDecoder().decode([Task].self, from: Data(json.utf8))) ?? []

        let summary: String
        if tasks.isEmpty {
            summary = "No open agent tasks."
        } else {
            let lines = tasks.prefix(6).map { task in
                task.tags.isEmpty ? "\(task.title) (\(task.list))"
                    : "\(task.title) (\(task.list), \(task.tags.joined(separator: ", ")))"
            }
            summary = "\(tasks.count) open task\(tasks.count == 1 ? "" : "s"): " + lines.joined(separator: "; ")
        }
        return .result(value: summary, dialog: IntentDialog(stringLiteral: summary))
    }
}

struct CreateAgentTaskIntent: AppIntent {
    static let title: LocalizedStringResource = "Add Agent Task"
    static let description = IntentDescription("Creates a tagged task in the agent queue (Apple Reminders).")

    @Parameter(title: "Title")
    var taskTitle: String

    @Parameter(title: "List", default: "Code Tasks")
    var list: String

    @Parameter(title: "Tags (comma-separated)", default: "claude")
    var tags: String

    static var parameterSummary: some ParameterSummary {
        Summary("Add agent task \(\.$taskTitle)") {
            \.$list
            \.$tags
        }
    }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        var args = ["add"] + CLI.opt("--list", list)
        for tag in tags.split(separator: ",") {
            let trimmed = tag.trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty { args += CLI.opt("--tag", trimmed) }
        }
        args += CLI.positionals(taskTitle)
        _ = try CLI.run(args, timeout: CLI.defaultTimeout)
        return .result(dialog: IntentDialog(stringLiteral: "Added \"\(taskTitle)\" to \(list)."))
    }
}

struct TriageInboxIntent: AppIntent, LongRunningIntent {
    static let title: LocalizedStringResource = "Triage Agent Inbox"
    static let description = IntentDescription("Classifies and routes untagged reminders in the inbox: agent work gets tagged and filed, personal items get a [personal] tag.")

    @Parameter(title: "Inbox List", default: "Reminders")
    var inbox: String

    static var parameterSummary: some ParameterSummary {
        Summary("Triage \(\.$inbox) inbox")
    }

    func perform() async throws -> some IntentResult & ProvidesDialog & ReturnsValue<String> {
        let outcome = try await performBackgroundTask {
            progress.totalUnitCount = 1
            defer { progress.completedUnitCount = 1 }
            let json = try CLI.run(["triage"] + CLI.opt("--inbox", inbox) + ["--apply"], timeout: CLI.triageIntentTimeout)
            // Parse the small result to speak a count; fall back to raw on any change.
            var spoken = "Triage complete."
            if let data = json.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let actions = obj["actions"] as? [[String: Any]] {
                let agents = actions.filter { ($0["kind"] as? String) == "agent" }.count
                let personal = actions.filter { ($0["kind"] as? String) == "personal" }.count
                if actions.isEmpty {
                    spoken = "Nothing to triage — the inbox has no untagged items."
                } else {
                    spoken = "Triaged \(actions.count) item\(actions.count == 1 ? "" : "s"): \(agents) routed to agents, \(personal) marked personal."
                }
            }
            return (json, spoken)
        }
        return .result(value: outcome.0, dialog: IntentDialog(stringLiteral: outcome.1))
    }
}

struct AgentStatusIntent: AppIntent {
    static let title: LocalizedStringResource = "Agent Status Report"
    static let description = IntentDescription("Speaks what the agents did recently: dispatch outcomes, agent actions, tasks due today, and today's calendar load.")

    @Parameter(title: "Since (e.g. 2026-07-07 or ISO8601)", default: nil)
    var since: String?

    static var parameterSummary: some ParameterSummary {
        Summary("What did my agents do?") {
            \.$since
        }
    }

    func perform() async throws -> some IntentResult & ProvidesDialog & ReturnsValue<String> {
        var args = ["digest"]
        if let since, !since.isEmpty { args += CLI.opt("--since", since) }
        let json = try CLI.run(args, timeout: CLI.statusIntentTimeout)

        struct Digest: Decodable {
            struct Line: Decodable { let agent: String; let status: String }
            struct Item: Decodable { let title: String }
            let dispatches: [Line]
            let auditActions: Int
            let dueToday: [Item]
            let events: [Item]
        }
        guard let d = try? JSONDecoder().decode(Digest.self, from: Data(json.utf8)) else {
            return .result(value: json, dialog: "Couldn't read the digest.")
        }

        let ok = d.dispatches.filter { $0.status == "succeeded" }.count
        let failed = d.dispatches.count - ok
        var parts: [String] = []
        if d.dispatches.isEmpty {
            parts.append("No agent runs")
        } else {
            parts.append("\(d.dispatches.count) agent run\(d.dispatches.count == 1 ? "" : "s"): \(ok) succeeded"
                + (failed > 0 ? ", \(failed) failed" : ""))
        }
        parts.append("\(d.auditActions) action\(d.auditActions == 1 ? "" : "s") in the audit log")
        parts.append(d.dueToday.isEmpty ? "nothing due today"
            : "\(d.dueToday.count) task\(d.dueToday.count == 1 ? "" : "s") due today: "
              + d.dueToday.prefix(3).map(\.title).joined(separator: ", "))
        parts.append(d.events.isEmpty ? "calendar is clear"
            : "\(d.events.count) event\(d.events.count == 1 ? "" : "s") on the calendar")
        let spoken = parts.joined(separator: ". ") + "."
        return .result(value: spoken, dialog: IntentDialog(stringLiteral: spoken))
    }
}

struct AgentTasksShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: QueryAgentTasksIntent(),
            phrases: [
                "Check agent tasks in \(.applicationName)",
                "What's in my \(.applicationName) queue",
            ],
            shortTitle: "Check Agent Tasks",
            systemImageName: "checklist"
        )
        AppShortcut(
            intent: CreateAgentTaskIntent(),
            phrases: [
                "Add an agent task in \(.applicationName)",
            ],
            shortTitle: "Add Agent Task",
            systemImageName: "plus.circle"
        )
        AppShortcut(
            intent: AgentStatusIntent(),
            phrases: [
                "What did my agents do in \(.applicationName)",
                "Agent status in \(.applicationName)",
            ],
            shortTitle: "Agent Status",
            systemImageName: "waveform.and.person.filled"
        )
        AppShortcut(
            intent: TriageInboxIntent(),
            phrases: [
                "Triage my \(.applicationName) inbox",
                "Triage my inbox in \(.applicationName)",
            ],
            shortTitle: "Triage Inbox",
            systemImageName: "tray.and.arrow.down"
        )
        AppShortcut(
            intent: AskAgentTasksIntent(),
            phrases: [
                "Ask \(.applicationName)",
                "Ask about the queue in \(.applicationName)",
            ],
            shortTitle: "Ask Agent Tasks",
            systemImageName: "sparkle.magnifyingglass"
        )
    }
}
