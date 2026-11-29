import AppKit
import Darwin
import Foundation

/// Shared config-root resolution (`APPLE_TASKS_CONFIG_DIR` → `~/.config/apple-tasks`)
/// and owner-only (`0o700` dir / `0o600` file) atomic writes for app-side stores.
enum PrivateConfigIO {
    static let directoryMode: mode_t = 0o700
    static let fileMode: mode_t = 0o600

    static func configDirectory(
        env: [String: String] = ProcessInfo.processInfo.environment,
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        if let override = env["APPLE_TASKS_CONFIG_DIR"], !override.isEmpty {
            let expanded = (override as NSString).expandingTildeInPath
            return URL(fileURLWithPath: expanded, isDirectory: true)
        }
        return home.appendingPathComponent(".config/apple-tasks", isDirectory: true)
    }

    /// Ensure `dir` exists as a real directory (not a symlink) with `0o700` permissions.
    static func ensurePrivateDirectory(_ dir: URL) throws {
        let path = dir.path
        var st = stat()
        if lstat(path, &st) == 0 {
            guard (st.st_mode & S_IFMT) == S_IFDIR else {
                throw configError("Config path is not a directory: \(path)")
            }
            let current = st.st_mode & 0o777
            let tightened = current & directoryMode
            if tightened != current {
                guard chmod(path, tightened) == 0 else {
                    throw posixError("Failed to tighten permissions on \(path)", errno: errno)
                }
            }
            return
        }
        guard errno == ENOENT else {
            throw posixError("Failed to inspect \(path)", errno: errno)
        }
        try FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: Int(directoryMode)]
        )
        guard lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else {
            throw configError("Config path is not a directory: \(path)")
        }
        // createDirectory masks attributes by umask; set 0o700 explicitly.
        guard chmod(path, directoryMode) == 0 else {
            throw posixError("Failed to set permissions on \(path)", errno: errno)
        }
    }

    /// Write `data` to a new `0o600` temp file in `destination`'s directory via
    /// `open(..., O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)`, then atomically
    /// `rename` (or `link` when `overwrite == false`) into place.
    static func writePrivateFile(_ data: Data, to destination: URL, overwrite: Bool = true) throws {
        let dstPath = destination.path
        var dstStat = stat()
        if lstat(dstPath, &dstStat) == 0 {
            let kind = dstStat.st_mode & S_IFMT
            guard kind == S_IFREG else {
                throw configError("Refusing to overwrite non-regular file: \(dstPath)")
            }
            if !overwrite { return }
        } else if errno != ENOENT {
            throw posixError("Failed to inspect \(dstPath)", errno: errno)
        }

        let dir = destination.deletingLastPathComponent()
        let tempURL = dir.appendingPathComponent(".\(destination.lastPathComponent).tmp-\(UUID().uuidString)")
        let tempPath = tempURL.path

        let fd = Darwin.open(tempPath, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, fileMode)
        guard fd >= 0 else {
            throw posixError("Failed to create temporary file in \(dir.path)", errno: errno)
        }

        var closed = false
        var installed = false
        defer {
            if !closed { _ = Darwin.close(fd) }
            if !installed { _ = Darwin.unlink(tempPath) }
        }

        if Darwin.fchmod(fd, fileMode) != 0 {
            throw posixError("Failed to set 0600 permissions on temporary file", errno: errno)
        }

        try data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var written = 0
            while written < rawBuffer.count {
                let n = Darwin.write(fd, base.advanced(by: written), rawBuffer.count - written)
                if n > 0 {
                    written += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    throw posixError("Failed to write \(dstPath)", errno: errno)
                }
            }
        }

        closed = true
        guard Darwin.close(fd) == 0 else {
            throw posixError("Failed to close temporary file for \(dstPath)", errno: errno)
        }

        if overwrite {
            guard Darwin.rename(tempPath, dstPath) == 0 else {
                throw posixError("Failed to replace \(dstPath)", errno: errno)
            }
            installed = true
        } else {
            if Darwin.link(tempPath, dstPath) != 0 && errno != EEXIST {
                throw posixError("Failed to link \(dstPath)", errno: errno)
            }
        }
    }

    static func configError(_ message: String) -> NSError {
        NSError(domain: "AgentTasks", code: 6, userInfo: [NSLocalizedDescriptionKey: message])
    }

    static func posixError(_ context: String, errno code: Int32) -> NSError {
        let detail = String(cString: strerror(code))
        return NSError(
            domain: "AgentTasks", code: 6,
            userInfo: [NSLocalizedDescriptionKey: "\(context): \(detail)"]
        )
    }
}

/// Read/write `workdirs` in ~/.config/apple-tasks/agents.json without clobbering
/// the rest of the config (agents, triage, etc.).
enum WorkdirsStore {
    static var configURL: URL {
        PrivateConfigIO.configDirectory()
            .appendingPathComponent("agents.json")
    }

    struct Entry: Identifiable, Hashable {
        var id: String { tag }
        let tag: String
        let path: String
    }

    static func load(configURL: URL = Self.configURL) -> [Entry] {
        guard let data = try? Data(contentsOf: configURL),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let workdirs = root["workdirs"] as? [String: String] else {
            return []
        }
        return workdirs
            .map { Entry(tag: $0.key, path: ($0.value as NSString).expandingTildeInPath) }
            .sorted { $0.tag.localizedCaseInsensitiveCompare($1.tag) == .orderedAscending }
    }

    /// Upsert a workdir tag → absolute path. Creates a minimal agents.json if missing;
    /// fails closed if an existing agents.json cannot be read or parsed.
    @discardableResult
    static func upsert(tag: String, path: String, configURL: URL = Self.configURL) throws -> Entry {
        let cleanedTag = sanitizeTag(tag)
        guard !cleanedTag.isEmpty else {
            throw NSError(domain: "AgentTasks", code: 4,
                          userInfo: [NSLocalizedDescriptionKey: "Invalid workdir tag"])
        }
        var absPath = (path as NSString).expandingTildeInPath
        absPath = URL(fileURLWithPath: absPath).standardizedFileURL.path
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: absPath, isDirectory: &isDir), isDir.boolValue else {
            throw NSError(domain: "AgentTasks", code: 4,
                          userInfo: [NSLocalizedDescriptionKey: "Not a directory: \(absPath)"])
        }

        let dir = configURL.deletingLastPathComponent()
        try PrivateConfigIO.ensurePrivateDirectory(dir)

        var root: [String: Any]
        var st = stat()
        if lstat(configURL.path, &st) == 0 {
            guard (st.st_mode & S_IFMT) == S_IFREG else {
                throw PrivateConfigIO.configError("Existing \(configURL.path) is not a regular file")
            }
            let data: Data
            do {
                data = try Data(contentsOf: configURL)
            } catch {
                throw PrivateConfigIO.configError(
                    "Could not read existing \(configURL.path): \(error.localizedDescription)")
            }
            let parsed: Any
            do {
                parsed = try JSONSerialization.jsonObject(with: data)
            } catch {
                throw PrivateConfigIO.configError(
                    "Existing \(configURL.path) is not valid JSON: \(error.localizedDescription)")
            }
            guard let obj = parsed as? [String: Any] else {
                throw PrivateConfigIO.configError(
                    "Existing \(configURL.path) must contain a top-level JSON object")
            }
            root = obj
        } else if errno == ENOENT {
            root = ["agents": [String: Any](), "requireAutoTag": true]
        } else {
            throw PrivateConfigIO.posixError("Could not inspect \(configURL.path)", errno: errno)
        }

        var workdirs: [String: String]
        if let rawWorkdirs = root["workdirs"], !(rawWorkdirs is NSNull) {
            guard let existing = rawWorkdirs as? [String: String] else {
                throw PrivateConfigIO.configError(
                    "Existing \(configURL.path) has an invalid \"workdirs\" object")
            }
            workdirs = existing
        } else {
            workdirs = [:]
        }
        workdirs[cleanedTag] = absPath
        root["workdirs"] = workdirs

        let out = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys])
        try PrivateConfigIO.writePrivateFile(out, to: configURL)
        return Entry(tag: cleanedTag, path: absPath)
    }

    /// First task tag that matches a configured workdir (case-insensitive), if any.
    static func matchingTag(in tags: [String], workdirs: [Entry]? = nil) -> String? {
        let entries = workdirs ?? load()
        let keys = Dictionary(uniqueKeysWithValues: entries.map { ($0.tag.lowercased(), $0.tag) })
        for tag in tags {
            if let match = keys[tag.lowercased()] { return match }
        }
        return nil
    }

    static func sanitizeTag(_ raw: String) -> String {
        let lowered = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let mapped = lowered.map { ch -> Character in
            if ch.isLetter || ch.isNumber || ch == "-" || ch == "_" { return ch }
            return "-"
        }
        var s = String(mapped)
        while s.contains("--") { s = s.replacingOccurrences(of: "--", with: "-") }
        return s.trimmingCharacters(in: CharacterSet(charactersIn: "-_"))
    }

    static func tagFromDirectoryName(_ path: String) -> String {
        let name = URL(fileURLWithPath: path).lastPathComponent
        let tag = sanitizeTag(name)
        return tag.isEmpty ? "repo" : tag
    }

    /// Modal directory picker. Returns nil if the user cancels.
    @MainActor
    static func pickDirectory(startingAt: String? = nil) -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.prompt = "Choose"
        panel.message = "Select the git repository / working directory for this workdir tag."
        if let startingAt {
            panel.directoryURL = URL(fileURLWithPath: (startingAt as NSString).expandingTildeInPath)
        }
        guard panel.runModal() == .OK else { return nil }
        return panel.url
    }
}
