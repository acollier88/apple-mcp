import Darwin
import Foundation

/// What a local probe saw. Built without throwing. Tests construct this
/// directly so they never launch `gate` or read the real home directory.
struct GatehouseProbeFacts: Equatable {
    var statusCode: Int32?
    var statusStdout: String = ""
    /// Bodies of passkey files that existed and were readable.
    var passkeyJSON: [Data] = []
    /// Text of a hooks marker file, when one was readable.
    var hooksText: String?
    /// `~/.gatehouse/run/ctl.sock` exists.
    var ctlSocketExists: Bool = false
    /// Text of the host gatehouse `policy.toml`, when one was readable.
    var policyText: String? = nil
}

/// Doctor's gatehouse report. Missing gatehouse is these fields, not an error.
struct GatehouseDoctorStatus: Codable, Equatable {
    let running: Bool
    let passkeyEnrolled: Bool
    let hooksFailClosed: Bool
    let unsandboxedLanes: [String]
    /// The host policy has the shipped `__approve_strong` ask_strong rule.
    /// Without it `approve request` keeps the ntfy/CLI path.
    var strongApprovalPolicy: Bool = false
    let note: String
}

/// Detection and the `gate ask` delegation used by `approve request`.
///
/// Running: `gate status` prints the gatehoused status line (exit 0), or the
/// control socket from gatehouse's runtime dir exists. Enrolled: a non-empty
/// JSON array in `passkeys.json` / `passkeys-phone.json` under the gatehouse
/// data dir (`GATEHOUSE_DATA_DIR`, else Application Support, else
/// `~/.local/share/gatehouse` as the README's data path). Hooks fail-closed:
/// a hooks file sets `fail_closed = true` (the shipped `gate hook` adapter
/// returns "ask" when the broker is down, which is not fail-closed).
enum GatehouseClient {
    static func daemonRunning(_ facts: GatehouseProbeFacts) -> Bool {
        if facts.statusCode == 0 {
            let stdout = facts.statusStdout
            if stdout.contains("gatehoused") || stdout.contains("pending approvals") {
                return true
            }
        }
        return facts.ctlSocketExists
    }

    static func passkeyEnrolled(_ facts: GatehouseProbeFacts) -> Bool {
        for data in facts.passkeyJSON {
            if let arr = try? JSONSerialization.jsonObject(with: data) as? [Any], !arr.isEmpty {
                return true
            }
        }
        return false
    }

    /// True only when a hooks file explicitly opts into fail-closed.
    static func hooksFailClosed(_ facts: GatehouseProbeFacts) -> Bool {
        guard let text = facts.hooksText else { return false }
        let compact = text.lowercased().filter { !$0.isWhitespace && $0 != "_" }
        return compact.contains("failclosed=true") || compact.contains("\"failclosed\":true")
    }

    /// Delegate only when the decision would really be ask_strong: daemon up,
    /// passkey enrolled, and the host policy carries the `__approve_strong`
    /// ask_strong rule. Without that rule the argv falls to a plain "ask",
    /// which any local `gate approve` caller (an agent included) can answer.
    static func delegatesApprovals(_ facts: GatehouseProbeFacts) -> Bool {
        daemonRunning(facts) && passkeyEnrolled(facts) && strongApprovalPolicy(facts)
    }

    /// A `[[rules]]` block in the host policy that names `__approve_strong`
    /// and has tier `ask_strong`.
    static func strongApprovalPolicy(_ facts: GatehouseProbeFacts) -> Bool {
        guard let text = facts.policyText else { return false }
        let blocks = text.components(separatedBy: "[[rules]]").dropFirst()
        return blocks.contains { block in
            let body = block.components(separatedBy: "\n")
                .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("#") }
                .joined(separator: "\n")
            let compact = body.filter { !$0.isWhitespace }
            return compact.contains("__approve_strong") && compact.contains("tier=\"ask_strong\"")
        }
    }

    static func doctorStatus(agents: [String: AgentsConfig.Agent],
                              facts: GatehouseProbeFacts) -> GatehouseDoctorStatus {
        let running = daemonRunning(facts)
        let enrolled = passkeyEnrolled(facts)
        let failClosed = hooksFailClosed(facts)
        let strongPolicy = strongApprovalPolicy(facts)
        let unsandboxed = agents.keys.filter { agents[$0]?.sandbox?.isGatehouse != true }.sorted()
        var notes: [String] = []
        if !running {
            notes.append("gatehouse not detected (gate status did not report a running daemon)")
        } else if !enrolled {
            notes.append("gatehoused is running; no passkey enrolled (gate enroll)")
        } else {
            notes.append("gatehoused is running and a passkey is enrolled")
        }
        if running && enrolled && !strongPolicy {
            notes.append("host policy has no __approve_strong ask_strong rule (merge examples/gatehouse/apple-tasks-policy.toml); approvals stay on ntfy/CLI")
        }
        if !failClosed {
            notes.append("hooks are not fail-closed (shipped gate hook returns ask when the broker is unreachable; set fail_closed = true in gatehouse hooks.toml)")
        }
        if !unsandboxed.isEmpty {
            notes.append("unsandboxed lanes: \(unsandboxed.joined(separator: ", "))")
        }
        return GatehouseDoctorStatus(
            running: running,
            passkeyEnrolled: enrolled,
            hooksFailClosed: failClosed,
            unsandboxedLanes: unsandboxed,
            strongApprovalPolicy: strongPolicy,
            note: notes.joined(separator: "; "))
    }

    /// `nil` leaves the approval pending (timeout, gate missing, or an
    /// unexpected exit). `approved` / `denied` match `gate ask` exit 0 / 2.
    static func interpretAsk(code: Int32, timedOut: Bool) -> String? {
        if timedOut { return nil }
        switch code {
        case 0: return "approved"
        case 2: return "denied"
        default: return nil
        }
    }

    static let fixedSearchPath = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

    /// Resolves the current UID's home directory from the system user database
    /// (`getpwuid_r` / `getpwuid`) so environment variables like
    /// `CFFIXED_USER_HOME` cannot redirect `FileManager.default.homeDirectoryForCurrentUser`.
    static func trustedHome() -> URL {
        var pwd = passwd()
        var result: UnsafeMutablePointer<passwd>?
        let bufSize = max(Int(sysconf(_SC_GETPW_R_SIZE_MAX)), 1024)
        var buffer = [CChar](repeating: 0, count: bufSize)
        let rc = buffer.withUnsafeMutableBufferPointer { buf in
            getpwuid_r(getuid(), &pwd, buf.baseAddress, buf.count, &result)
        }
        if rc == 0, let pw = result, let dirPtr = pw.pointee.pw_dir {
            let path = String(cString: dirPtr)
            if !path.isEmpty {
                return URL(fileURLWithPath: path, isDirectory: true)
            }
        }
        if let pw = getpwuid(getuid()), let dirPtr = pw.pointee.pw_dir {
            let path = String(cString: dirPtr)
            if !path.isEmpty {
                return URL(fileURLWithPath: path, isDirectory: true)
            }
        }
        return FileManager.default.homeDirectoryForCurrentUser
    }

    /// Minimal scrubbed environment for spawning `gate` (`status` / `ask`) and
    /// the detached `approve gate-wait` child: only `HOME`, `USER`, `LOGNAME`,
    /// `TMPDIR`, a fixed `PATH`, and explicit `extra` entries. Explicitly
    /// strips `GATEHOUSE_*`, `DYLD_*`, and `CFFIXED_USER_HOME` so an untrusted
    /// caller cannot spoof `ctl.sock` / config roots or inject dynamic libraries.
    static func scrubbedEnvironment(
        from parent: [String: String] = ProcessInfo.processInfo.environment,
        home: URL = trustedHome(),
        extra: [String: String] = [:]
    ) -> [String: String] {
        var out: [String: String] = [
            "HOME": home.path,
            "PATH": fixedSearchPath,
        ]
        let user = parent["USER"].flatMap { $0.isEmpty ? nil : $0 } ?? NSUserName()
        if !user.isEmpty {
            out["USER"] = user
        }
        let logname = parent["LOGNAME"].flatMap { $0.isEmpty ? nil : $0 } ?? out["USER"]
        if let logname, !logname.isEmpty {
            out["LOGNAME"] = logname
        }
        let tmpdir = parent["TMPDIR"].flatMap { $0.isEmpty ? nil : $0 }
            ?? FileManager.default.temporaryDirectory.path
        if !tmpdir.isEmpty {
            out["TMPDIR"] = tmpdir
        }
        for (key, value) in extra {
            let upper = key.uppercased()
            guard !upper.hasPrefix("GATEHOUSE_"),
                  !upper.hasPrefix("DYLD_"),
                  upper != "CFFIXED_USER_HOME" else { continue }
            out[key] = value
        }
        return out.filter { key, _ in
            let upper = key.uppercased()
            return !upper.hasPrefix("GATEHOUSE_")
                && !upper.hasPrefix("DYLD_")
                && upper != "CFFIXED_USER_HOME"
        }
    }

    /// Live probe. Never throws. Does not run during unit tests unless a test
    /// calls it; doctor and `approve request` are the callers. By default
    /// (`allowEnvOverrides == false`), `GATEHOUSE_*` overrides in `env` are
    /// ignored and paths resolve strictly under `home` (`trustedHome()`).
    static func observe(
        env: [String: String] = ProcessInfo.processInfo.environment,
        home: URL = trustedHome(),
        allowEnvOverrides: Bool = false,
        isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) },
        runStatus: ((URL, [String: String]) -> (status: Int32, stdout: String)?)? = nil
    ) -> GatehouseProbeFacts {
        var facts = GatehouseProbeFacts()
        let childEnv = scrubbedEnvironment(from: env, home: home)
        if let gate = gateExecutable(home: home, isExecutable: isExecutable) {
            if let runStatus {
                if let outcome = runStatus(gate, childEnv) {
                    facts.statusCode = outcome.status
                    facts.statusStdout = outcome.stdout
                }
            } else if let result = try? ProcessRunner.run(
                gate,
                ["status"],
                environment: childEnv,
                timeout: 3
            ) {
                facts.statusCode = result.status
                facts.statusStdout = result.stdoutString
            }
        }
        let socket = ctlSocketPath(env: env, home: home, allowEnvOverrides: allowEnvOverrides)
        facts.ctlSocketExists = FileManager.default.fileExists(atPath: socket)
        for url in passkeyURLs(env: env, home: home, allowEnvOverrides: allowEnvOverrides) {
            if let data = try? Data(contentsOf: url), !data.isEmpty {
                facts.passkeyJSON.append(data)
            }
        }
        for url in policyURLs(env: env, home: home, allowEnvOverrides: allowEnvOverrides) {
            if let text = try? String(contentsOf: url, encoding: .utf8), !text.isEmpty {
                facts.policyText = text
                break
            }
        }
        for url in hooksURLs(env: env, home: home, allowEnvOverrides: allowEnvOverrides) {
            if let text = try? String(contentsOf: url, encoding: .utf8), !text.isEmpty {
                facts.hooksText = text
                break
            }
        }
        return facts
    }

    static func ctlSocketPath(
        env: [String: String] = [:],
        home: URL = trustedHome(),
        allowEnvOverrides: Bool = false
    ) -> String {
        let root: URL
        if allowEnvOverrides, let raw = env["GATEHOUSE_RUNTIME_DIR"], !raw.isEmpty {
            root = URL(fileURLWithPath: (raw as NSString).expandingTildeInPath, isDirectory: true)
        } else {
            root = home.appendingPathComponent(".gatehouse/run", isDirectory: true)
        }
        return root.appendingPathComponent("ctl.sock").path
    }

    static func passkeyURLs(
        env: [String: String] = [:],
        home: URL = trustedHome(),
        allowEnvOverrides: Bool = false
    ) -> [URL] {
        var roots: [URL] = []
        if allowEnvOverrides, let raw = env["GATEHOUSE_DATA_DIR"], !raw.isEmpty {
            roots.append(URL(fileURLWithPath: (raw as NSString).expandingTildeInPath, isDirectory: true))
        }
        roots.append(home.appendingPathComponent("Library/Application Support/gatehouse", isDirectory: true))
        roots.append(home.appendingPathComponent(".local/share/gatehouse", isDirectory: true))
        return roots.flatMap {
            [$0.appendingPathComponent("passkeys.json"), $0.appendingPathComponent("passkeys-phone.json")]
        }
    }

    /// Same roots as `hooksURLs`: Application Support (plus `$GATEHOUSE_CONFIG_DIR`
    /// only when tests explicitly set `allowEnvOverrides: true`).
    static func policyURLs(
        env: [String: String] = [:],
        home: URL = trustedHome(),
        allowEnvOverrides: Bool = false
    ) -> [URL] {
        hooksURLs(env: env, home: home, allowEnvOverrides: allowEnvOverrides).map {
            $0.deletingLastPathComponent().appendingPathComponent("policy.toml")
        }
    }

    static func hooksURLs(
        env: [String: String] = [:],
        home: URL = trustedHome(),
        allowEnvOverrides: Bool = false
    ) -> [URL] {
        var roots: [URL] = []
        if allowEnvOverrides, let raw = env["GATEHOUSE_CONFIG_DIR"], !raw.isEmpty {
            roots.append(URL(fileURLWithPath: (raw as NSString).expandingTildeInPath, isDirectory: true))
        }
        roots.append(home.appendingPathComponent("Library/Application Support/gatehouse", isDirectory: true))
        return roots.map { $0.appendingPathComponent("hooks.toml") }
    }

    /// `gate` from fixed install locations, never from `PATH`: the caller of
    /// `approve request` is usually the agent, which controls its own PATH
    /// and could otherwise put a `gate` that always exits 0 in front.
    static func gateExecutable(
        home: URL = trustedHome(),
        isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) -> URL? {
        let candidates = [
            "/opt/homebrew/bin/gate",
            "/usr/local/bin/gate",
            home.appendingPathComponent(".cargo/bin/gate").path,
            home.appendingPathComponent(".local/bin/gate").path,
        ]
        return candidates.first(where: isExecutable).map { URL(fileURLWithPath: $0) }
    }

    /// Blocks until `gate ask` returns, or `timeout`. The argv is the one the
    /// shipped policy fragment marks `ask_strong`. A missing `gate` binary
    /// yields nil (the row stays pending). Run from the detached
    /// `approve gate-wait` process, not from the agent's own call.
    static func askStrong(
        token: String,
        question: String,
        timeout: TimeInterval,
        env: [String: String] = ProcessInfo.processInfo.environment,
        home: URL = trustedHome(),
        isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) },
        runAsk: ((URL, [String], [String: String], TimeInterval) throws -> ProcessResult)? = nil
    ) -> String? {
        guard let gate = gateExecutable(home: home, isExecutable: isExecutable) else { return nil }
        let childEnv = scrubbedEnvironment(from: env, home: home)
        let argv = ["ask", "--json", "--", "apple-tasks", "__approve_strong", token, question]
        let budget = max(timeout, 1)
        let result: ProcessResult
        do {
            if let runAsk {
                result = try runAsk(gate, argv, childEnv, budget)
            } else {
                result = try ProcessRunner.run(
                    gate,
                    argv,
                    environment: childEnv,
                    timeout: budget)
            }
        } catch {
            return nil
        }
        return interpretAsk(code: result.status, timedOut: result.timedOut)
    }

    /// State key marking an approval whose only valid answer is gatehouse's.
    static func channelKey(_ token: String) -> String { "approval.channel.\(token)" }
}
