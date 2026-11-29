import Foundation
import Network

public enum BindMode: String, Sendable {
    case tailscale
    case loopback
}

public enum BindError: Error, CustomStringConvertible, Equatable, Sendable {
    case lanBindRequiresFlag
    case invalidAddress(String)

    public var description: String {
        switch self {
        case .lanBindRequiresFlag:
            return "refusing 0.0.0.0 / wildcard bind without --unsafe-lan-bind"
        case .invalidAddress(let s):
            return "invalid bind address: \(s)"
        }
    }
}

public enum BindResolver {
    /// Resolve the listen host. Never returns a wildcard unless `unsafeLan` is true.
    public static func host(mode: BindMode, explicit: String?, unsafeLan: Bool) throws -> String {
        if let raw = explicit {
            if isWildcard(raw) && !unsafeLan {
                throw BindError.lanBindRequiresFlag
            }
            let normalized = try normalizeExplicitHost(raw)
            if isWildcard(normalized) && !unsafeLan {
                throw BindError.lanBindRequiresFlag
            }
            return normalized
        }
        if unsafeLan {
            throw BindError.lanBindRequiresFlag
        }
        switch mode {
        case .loopback:
            return "127.0.0.1"
        case .tailscale:
            return tailscaleIPv4() ?? "127.0.0.1"
        }
    }

    public static func isWildcard(_ host: String) -> Bool {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "*" {
            return true
        }
        if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") && trimmed.count >= 2 {
            let inner = String(trimmed.dropFirst().dropLast())
            guard let v6 = IPv6Address(inner) else { return false }
            return isWildcardIPv6(v6)
        }
        if let v4 = IPv4Address(trimmed) {
            return v4.rawValue.allSatisfy { $0 == 0 }
        }
        if let v6 = IPv6Address(trimmed) {
            return isWildcardIPv6(v6)
        }
        return false
    }

    public static func parsePort(_ raw: String) -> UInt16? {
        guard !raw.isEmpty, raw.allSatisfy({ $0.isASCII && $0.isWholeNumber }),
              let value = UInt16(raw), value >= 1 else {
            return nil
        }
        return value
    }

    private static func isWildcardIPv6(_ v6: IPv6Address) -> Bool {
        let bytes = Array(v6.rawValue)
        if bytes.allSatisfy({ $0 == 0 }) {
            return true
        }
        // IPv4-mapped IPv6 wildcard (::ffff:0.0.0.0)
        if bytes.count == 16,
           bytes[0..<10].allSatisfy({ $0 == 0 }),
           bytes[10] == 0xff, bytes[11] == 0xff,
           bytes[12..<16].allSatisfy({ $0 == 0 }) {
            return true
        }
        return false
    }

    private static func normalizeExplicitHost(_ raw: String) throws -> String {
        if raw.caseInsensitiveCompare("localhost") == .orderedSame {
            return "127.0.0.1"
        }
        if raw.hasPrefix("[") && raw.hasSuffix("]") && raw.count >= 2 {
            let inner = String(raw.dropFirst().dropLast())
            guard IPv6Address(inner) != nil else {
                throw BindError.invalidAddress(raw)
            }
            return inner
        }
        if isStrictIPv4(raw), IPv4Address(raw) != nil {
            return raw
        }
        if IPv6Address(raw) != nil {
            return raw
        }
        throw BindError.invalidAddress(raw)
    }

    static func isStrictIPv4(_ raw: String) -> Bool {
        var addr = in_addr()
        return raw.withCString { inet_pton(AF_INET, $0, &addr) == 1 }
    }

    public static func tailscaleIPv4() -> String? {
        guard let result = try? ChildProcess.run("/usr/bin/env", ["tailscale", "ip", "-4"], timeout: 10),
              !result.timedOut, result.status == 0 else { return nil }
        let text = String(data: result.stdout, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let ip = text.split(whereSeparator: { $0.isNewline || $0.isWhitespace }).first.map(String.init)
        guard let ip, isStrictIPv4(ip), IPv4Address(ip) != nil, !isWildcard(ip) else { return nil }
        return ip
    }
}
