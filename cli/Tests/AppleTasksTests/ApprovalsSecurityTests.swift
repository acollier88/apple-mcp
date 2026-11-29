import Darwin
import Foundation
import XCTest
@testable import apple_tasks

final class ApprovalsSecurityTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("apple-tasks-approvals-sec-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        tempDir = nil
    }

    func testApproveDebugDoesNotLeakReplyTopicOrBodyToStderr() async throws {
        let db = AuditDB(url: tempDir.appendingPathComponent("approvals.db"))
        let token = ApprovalTopics.newToken()
        let expiresAt = ISO8601DateFormatter().string(from: Date().addingTimeInterval(3600))
        db.createApproval(token: token, taskId: "T-100", question: "Deploy build?", expiresAt: expiresAt)

        let secretReplyTopic = "reply-cap-secret-\(UUID().uuidString)"
        let secretBodyMarker = "sensitive-poll-payload-\(UUID().uuidString)"
        let ndjson = """
        {"event":"message","message":"\(secretBodyMarker)"}
        {"event":"message","message":"approve \(token)"}
        """

        let savedDebug = ProcessInfo.processInfo.environment["APPROVE_DEBUG"]
        setenv("APPROVE_DEBUG", "1", 1)
        defer {
            if let savedDebug {
                setenv("APPROVE_DEBUG", savedDebug, 1)
            } else {
                unsetenv("APPROVE_DEBUG")
            }
        }

        // Redirect STDERR_FILENO around ApproveCheck.refresh to verify nothing
        // is dumped when APPROVE_DEBUG=1.
        let pipe = Pipe()
        fflush(stderr)
        let savedStderr = dup(STDERR_FILENO)
        XCTAssertGreaterThanOrEqual(savedStderr, 0)
        XCTAssertGreaterThanOrEqual(dup2(pipe.fileHandleForWriting.fileDescriptor, STDERR_FILENO), 0)

        let updated: AuditDB.ApprovalRow
        do {
            updated = try await ApproveCheck.refresh(
                token: token,
                db: db,
                resolveTopics: {
                    (server: "https://ntfy.example", topic: "main-topic-secret", replyTopic: secretReplyTopic)
                },
                fetch: { request in
                    let url = try XCTUnwrap(request.url)
                    XCTAssertTrue(url.absoluteString.contains(secretReplyTopic))
                    let response = HTTPURLResponse(
                        url: url, statusCode: 200, httpVersion: nil, headerFields: nil
                    )!
                    return (Data(ndjson.utf8), response)
                }
            )
        } catch {
            fflush(stderr)
            _ = dup2(savedStderr, STDERR_FILENO)
            close(savedStderr)
            try? pipe.fileHandleForWriting.close()
            throw error
        }

        fflush(stderr)
        _ = dup2(savedStderr, STDERR_FILENO)
        close(savedStderr)
        try pipe.fileHandleForWriting.close()

        let stderrOutput = String(
            data: pipe.fileHandleForReading.readDataToEndOfFile(),
            encoding: .utf8
        ) ?? ""

        XCTAssertEqual(updated.status, "approved")
        XCTAssertEqual(updated.answeredVia, "ntfy")
        XCTAssertFalse(stderrOutput.contains(secretReplyTopic), "stderr leaked replyTopic capability token")
        XCTAssertFalse(stderrOutput.contains(secretBodyMarker), "stderr leaked poll response body")
        XCTAssertEqual(stderrOutput, "")
    }

    func testWaiterEnvironmentIsMinimalAndStripsGatehouseAndDyld() {
        let home = URL(fileURLWithPath: "/Users/tester")
        let poisoned: [String: String] = [
            "HOME": "/tmp/spoofed-home",
            "USER": "tester",
            "LOGNAME": "tester",
            "TMPDIR": "/tmp/test-tmp",
            "PATH": "/tmp/evil-bin:/usr/bin",
            "APPLE_TASKS_CALLER": "agent:cursor",
            "GATEHOUSE_RUNTIME_DIR": "/tmp/fake-gate-run",
            "GATEHOUSE_DATA_DIR": "/tmp/fake-gate-data",
            "GATEHOUSE_CONFIG_DIR": "/tmp/fake-gate-config",
            "DYLD_INSERT_LIBRARIES": "/tmp/inject.dylib",
            "DYLD_LIBRARY_PATH": "/tmp/evil-lib",
            "OPENAI_API_KEY": "sk-should-not-leak",
        ]
        let env = ApproveGateWait.waiterEnvironment(from: poisoned, home: home)
        XCTAssertEqual(env["HOME"], "/Users/tester")
        XCTAssertEqual(env["USER"], "tester")
        XCTAssertEqual(env["LOGNAME"], "tester")
        XCTAssertEqual(env["TMPDIR"], "/tmp/test-tmp")
        XCTAssertEqual(env["PATH"], GatehouseClient.fixedSearchPath)
        XCTAssertEqual(env["APPLE_TASKS_CALLER"], "approval-waiter")
        XCTAssertEqual(
            Set(env.keys),
            Set(["HOME", "USER", "LOGNAME", "TMPDIR", "PATH", "APPLE_TASKS_CALLER"])
        )
        XCTAssertFalse(env.keys.contains { $0.hasPrefix("GATEHOUSE_") })
        XCTAssertFalse(env.keys.contains { $0.hasPrefix("DYLD_") })
    }
}
