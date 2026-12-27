import XCTest
@testable import XNUBoxBackground

@MainActor
final class BackgroundDaemonTests: XCTestCase {
    func testContinuedTaskIdentifierRequiresBundlePrefix() throws {
        let valid = try ContinuedTaskRunner.validatedIdentifier(
            for: "ffmpeg",
            bundleID: "io.xnubox.terminal"
        )
        XCTAssertEqual(valid, "io.xnubox.terminal.continued.ffmpeg")

        XCTAssertThrowsError(
            try ContinuedTaskRunner.validatedIdentifier(
                for: "com.other.app.ffmpeg",
                bundleID: "io.xnubox.terminal"
            )
        ) { error in
            XCTAssertEqual(
                error as? ContinuedTaskError,
                .invalidPrefix(
                    expectedPrefix: "io.xnubox.terminal.continued.",
                    actual: "com.other.app.ffmpeg"
                )
            )
        }
    }

    func testRemoteShellHelperPrefersMoshOverSSH() {
        let moshPlan = RemoteShellHelper.buildCommand(host: "dev@prod.local", preferMosh: true)
        XCTAssertTrue(moshPlan.usesMosh)
        XCTAssertEqual(moshPlan.command, "mosh dev@prod.local")

        let sshPlan = RemoteShellHelper.buildCommand(host: "dev@prod.local", preferMosh: false, sshPort: 2222)
        XCTAssertFalse(sshPlan.usesMosh)
        XCTAssertEqual(sshPlan.command, "ssh -p 2222 dev@prod.local")
        XCTAssertNotNil(sshPlan.recommendationNote)
    }

    func testFallbackLocationDisabledByDefault() {
        let fallback = FallbackLocationKeepAlive()
        XCTAssertFalse(fallback.isEnabled)
    }

    func testTabSnapshotRoundTrip() {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("xnubox-test-snapshot-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let guardObj = KillProtectionGuard(snapshotURL: tempURL)
        let sample = TerminalTabSnapshot(
            tabID: "tab-1",
            cwd: "/var/mobile/xnubox",
            env: ["TERM": "xterm-256color"],
            history: ["sshd", "daemon status"]
        )
        guardObj.onCollectTabsForSnapshot = { [sample] }
        guardObj.saveTabSnapshotNow(reason: "unit-test")

        let restored = guardObj.loadSavedTabSnapshots()
        XCTAssertEqual(restored.count, 1)
        XCTAssertEqual(restored.first?.cwd, sample.cwd)
        XCTAssertEqual(restored.first?.history, sample.history)
    }
}
