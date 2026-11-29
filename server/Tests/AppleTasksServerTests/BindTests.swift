import AppleTasksServerCore
import XCTest

final class BindTests: XCTestCase {
    func testLoopbackDefault() throws {
        let host = try BindResolver.host(mode: .loopback, explicit: nil, unsafeLan: false)
        XCTAssertEqual(host, "127.0.0.1")
    }

    func testWildcardRequiresFlag() {
        XCTAssertThrowsError(try BindResolver.host(mode: .loopback, explicit: "0.0.0.0", unsafeLan: false)) { error in
            guard case BindError.lanBindRequiresFlag = error else {
                return XCTFail("expected lanBindRequiresFlag, got \(error)")
            }
        }
    }

    func testWildcardAllowedWithFlag() throws {
        let host = try BindResolver.host(mode: .loopback, explicit: "0.0.0.0", unsafeLan: true)
        XCTAssertEqual(host, "0.0.0.0")
    }

    func testUnsafeLanWithoutExplicitIsRejected() {
        XCTAssertThrowsError(try BindResolver.host(mode: .loopback, explicit: nil, unsafeLan: true))
    }

    func testIPv6LoopbackAndBrackets() throws {
        XCTAssertFalse(BindResolver.isWildcard("::1"))
        XCTAssertFalse(BindResolver.isWildcard("[::1]"))
        XCTAssertEqual(try BindResolver.host(mode: .loopback, explicit: "::1", unsafeLan: false), "::1")
        XCTAssertEqual(try BindResolver.host(mode: .loopback, explicit: "[::1]", unsafeLan: false), "::1")
    }

    func testAlternateIPv6WildcardsAndStar() throws {
        let wildcards = [
            "0.0.0.0",
            "::",
            "::0",
            "0:0:0:0:0:0:0:0",
            "[::]",
            "[::0]",
            "[0:0:0:0:0:0:0:0]",
            "::ffff:0.0.0.0",
            "*"
        ]
        for w in wildcards {
            XCTAssertTrue(BindResolver.isWildcard(w), "expected isWildcard(\(w)) == true")
            XCTAssertThrowsError(
                try BindResolver.host(mode: .loopback, explicit: w, unsafeLan: false),
                "expected \(w) without --unsafe-lan-bind to throw"
            ) { error in
                XCTAssertEqual(error as? BindError, .lanBindRequiresFlag, "for \(w)")
            }
        }

        XCTAssertEqual(try BindResolver.host(mode: .loopback, explicit: "::0", unsafeLan: true), "::0")
        XCTAssertEqual(
            try BindResolver.host(mode: .loopback, explicit: "0:0:0:0:0:0:0:0", unsafeLan: true),
            "0:0:0:0:0:0:0:0"
        )
        XCTAssertEqual(try BindResolver.host(mode: .loopback, explicit: "[::]", unsafeLan: true), "::")
        XCTAssertThrowsError(try BindResolver.host(mode: .loopback, explicit: "*", unsafeLan: true)) { error in
            XCTAssertEqual(error as? BindError, .invalidAddress("*"))
        }
    }

    func testLocalhostNormalization() throws {
        XCTAssertFalse(BindResolver.isWildcard("localhost"))
        XCTAssertEqual(try BindResolver.host(mode: .loopback, explicit: "localhost", unsafeLan: false), "127.0.0.1")
        XCTAssertEqual(try BindResolver.host(mode: .loopback, explicit: "LOCALHOST", unsafeLan: false), "127.0.0.1")
    }

    func testInvalidHostRejected() {
        let invalidHosts = [
            "",
            "example.com",
            "999.999.999.999",
            "127.1",
            "12345",
            "[127.0.0.1]",
            "[::1",
            "::1]",
            "127.0.0.1:8745"
        ]
        for bad in invalidHosts {
            XCTAssertThrowsError(
                try BindResolver.host(mode: .loopback, explicit: bad, unsafeLan: false),
                "expected invalidAddress for '\(bad)'"
            ) { error in
                XCTAssertEqual(error as? BindError, .invalidAddress(bad))
            }
        }
    }

    func testServeHTTPStartRefusesUnparseableHostsAndPortZero() {
        for badHost in ["not-a-host", "localhost", "[::1]", "*", ""] {
            let server = ServeHTTP(config: ServeConfig(host: badHost, port: 8745, token: "secret"))
            XCTAssertThrowsError(try server.start(), "expected start() to reject '\(badHost)'") { error in
                XCTAssertEqual(error as? BindError, .invalidAddress(badHost))
            }
        }
        let zeroPort = ServeHTTP(config: ServeConfig(host: "127.0.0.1", port: 0, token: "secret"))
        XCTAssertThrowsError(try zeroPort.start()) { error in
            XCTAssertEqual(error as? BindError, .invalidAddress("0"))
        }
    }

    func testServeHTTPStartAcceptsIPv4AndIPv6Endpoints() throws {
        let v4Server = ServeHTTP(config: ServeConfig(host: "127.0.0.1", port: 58745, token: "secret"))
        defer { v4Server.stop() }
        XCTAssertNoThrow(try v4Server.start())

        let v6Server = ServeHTTP(config: ServeConfig(host: "::1", port: 58746, token: "secret"))
        defer { v6Server.stop() }
        XCTAssertNoThrow(try v6Server.start())
    }

    func testParsePortValidation() {
        XCTAssertEqual(BindResolver.parsePort("1"), 1)
        XCTAssertEqual(BindResolver.parsePort("8745"), 8745)
        XCTAssertEqual(BindResolver.parsePort("65535"), 65535)
        for bad in ["", "0", "-1", "65536", "99999", "abc", "8745 "] {
            XCTAssertNil(BindResolver.parsePort(bad), "expected nil for '\(bad)'")
        }
    }

    func testMainRejectsInvalidBindAndPortWithExitCode2() throws {
        let bin = Bundle(for: Self.self).bundleURL
            .deletingLastPathComponent()
            .appendingPathComponent("apple-tasks-server")
        guard FileManager.default.isExecutableFile(atPath: bin.path) else {
            throw XCTSkip("apple-tasks-server binary not adjacent to test bundle")
        }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("bind-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        func runServer(_ args: [String], serveJSON: String? = nil) throws -> (Int32, String) {
            let cfgDir = tempDir.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: cfgDir, withIntermediateDirectories: true)
            if let serveJSON {
                try Data(serveJSON.utf8).write(to: cfgDir.appendingPathComponent("serve.json"))
            }
            let proc = Process()
            proc.executableURL = bin
            proc.arguments = args
            proc.environment = [
                "APPLE_TASKS_SERVE_TOKEN": "test-token",
                "APPLE_TASKS_CONFIG_DIR": cfgDir.path
            ]
            let errPipe = Pipe()
            proc.standardError = errPipe
            proc.standardOutput = FileHandle.nullDevice
            try proc.run()
            proc.waitUntilExit()
            let stderr = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            return (proc.terminationStatus, stderr)
        }

        let badBindCLI = try runServer(["--bind", "bogus"])
        XCTAssertEqual(badBindCLI.0, 2)
        XCTAssertTrue(badBindCLI.1.contains("invalid bind mode"))

        let badBindFile = try runServer([], serveJSON: #"{"bind":"everywhere"}"#)
        XCTAssertEqual(badBindFile.0, 2)
        XCTAssertTrue(badBindFile.1.contains("invalid bind mode"))

        for badPort in ["abc", "0", "65536", "-5"] {
            let res = try runServer(["--port", badPort])
            XCTAssertEqual(res.0, 2, "for --port \(badPort)")
        }

        let badPortFile = try runServer([], serveJSON: #"{"port":0}"#)
        XCTAssertEqual(badPortFile.0, 2)

        let overflowPortFile = try runServer([], serveJSON: #"{"port":70000}"#)
        XCTAssertEqual(overflowPortFile.0, 2)
    }

    func testAuthConstantTime() {
        let req = HTTPRequest(
            method: "GET",
            path: "/v1/dispatches",
            headers: ["authorization": "Bearer secret-token"],
            body: Data()
        )
        let ok = ServeHTTP(config: ServeConfig(host: "127.0.0.1", port: 1, token: "secret-token"))
        let denied = ServeHTTP(config: ServeConfig(host: "127.0.0.1", port: 1, token: "other"))
        XCTAssertNotEqual(ok.route(req).status, 401)
        XCTAssertEqual(denied.route(req).status, 401)
    }

    func testHealthNeedsNoAuth() {
        let req = HTTPRequest(method: "GET", path: "/v1/health", headers: [:], body: Data())
        let server = ServeHTTP(config: ServeConfig(host: "127.0.0.1", port: 1, token: "x"))
        XCTAssertEqual(server.route(req).status, 200)
    }

    func testServerSourcesDoNotImportEventKit() throws {
        let here = URL(fileURLWithPath: #filePath)
        let sources = here
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources")
        var files: [URL] = []
        var pending = [sources]
        while let dir = pending.popLast() {
            let kids = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            for kid in kids {
                if kid.hasDirectoryPath { pending.append(kid) }
                else if kid.pathExtension == "swift" { files.append(kid) }
            }
        }
        XCTAssertFalse(files.isEmpty)
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            XCTAssertFalse(text.contains("import EventKit"), file.lastPathComponent)
            XCTAssertFalse(text.contains("EKEventStore"), file.lastPathComponent)
        }
    }
}
