import AppleTasksServerCore
import Foundation

struct ServeFile: Codable {
    var token: String?
    var port: Int?
    var bind: String?
}

@main
struct AppleTasksServerMain {
    static func main() throws {
        let args = Array(CommandLine.arguments.dropFirst())
        if args.contains("-h") || args.contains("--help") {
            fputs("""
            apple-tasks-server [--port N] [--bind tailscale|loopback] [--listen HOST] [--unsafe-lan-bind]
            Auth: APPLE_TASKS_SERVE_TOKEN, Keychain item serve.token (apple-tasks secret set serve.token), or ~/.config/apple-tasks/serve.json
            """, stderr)
            return
        }

        let file = loadServeFileOrExit()
        let envToken = ProcessInfo.processInfo.environment["APPLE_TASKS_SERVE_TOKEN"]
        let token: String
        if let envToken, !envToken.isEmpty {
            token = envToken
        } else if let keychain = KeychainSecret.read(account: "serve.token") {
            token = keychain
        } else {
            token = file.token ?? ""
        }
        guard !token.isEmpty else {
            fputs("APPLE_TASKS_SERVE_TOKEN, Keychain item serve.token, or serve.json token is required\n", stderr)
            exit(2)
        }

        let port: UInt16
        if let rawPort = flagValueOrExit("--port", args) {
            guard let parsed = BindResolver.parsePort(rawPort) else {
                fputs("invalid --port value '\(rawPort)' (expected integer in 1...65535)\n", stderr)
                exit(2)
            }
            port = parsed
        } else if let filePort = file.port {
            guard (1...65535).contains(filePort) else {
                fputs("invalid serve.json port '\(filePort)' (expected integer in 1...65535)\n", stderr)
                exit(2)
            }
            port = UInt16(filePort)
        } else {
            port = 8745
        }

        let bindName = flagValueOrExit("--bind", args) ?? file.bind ?? "tailscale"
        guard let mode = BindMode(rawValue: bindName) else {
            fputs("invalid bind mode '\(bindName)' (expected tailscale or loopback)\n", stderr)
            exit(2)
        }

        let explicit = flagValueOrExit("--listen", args)
        let unsafeLan = args.contains("--unsafe-lan-bind")
        let host: String
        do {
            host = try BindResolver.host(mode: mode, explicit: explicit, unsafeLan: unsafeLan)
        } catch {
            fputs("\(error)\n", stderr)
            exit(2)
        }

        let server = ServeHTTP(config: ServeConfig(host: host, port: port, token: token))
        try server.runForever()
    }

    static func loadServeFileOrExit() -> ServeFile {
        let configDir: URL
        if let raw = ProcessInfo.processInfo.environment["APPLE_TASKS_CONFIG_DIR"], !raw.isEmpty {
            configDir = URL(fileURLWithPath: (raw as NSString).expandingTildeInPath, isDirectory: true)
        } else {
            configDir = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".config/apple-tasks", isDirectory: true)
        }
        let url = configDir.appendingPathComponent("serve.json")
        guard FileManager.default.fileExists(atPath: url.path) else {
            return ServeFile()
        }
        guard let data = try? Data(contentsOf: url) else {
            return ServeFile()
        }
        do {
            return try JSONDecoder().decode(ServeFile.self, from: data)
        } catch {
            fputs("invalid serve.json: \(error.localizedDescription)\n", stderr)
            exit(2)
        }
    }

    static func flagValueOrExit(_ name: String, _ args: [String]) -> String? {
        let prefix = "\(name)="
        var found: String?
        var i = 0
        while i < args.count {
            let arg = args[i]
            if arg == name {
                guard args.indices.contains(i + 1) else {
                    fputs("missing value for \(name)\n", stderr)
                    exit(2)
                }
                found = args[i + 1]
                i += 2
                continue
            }
            if arg.hasPrefix(prefix) {
                found = String(arg.dropFirst(prefix.count))
            }
            i += 1
        }
        return found
    }
}
