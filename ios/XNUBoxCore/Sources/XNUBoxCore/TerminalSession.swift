import Foundation
import XNUBoxBackground

public struct CommandBlock: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let command: String
    public let cwd: String
    public let tierBadge: String
    public let startedAt: Date
    public var output: String
    public var exitCode: Int32
    public var durationMs: Int

    public init(
        id: UUID = UUID(),
        command: String,
        cwd: String,
        tierBadge: String = "Tier 1",
        startedAt: Date = Date(),
        output: String,
        exitCode: Int32 = 0,
        durationMs: Int = 0
    ) {
        self.id = id
        self.command = command
        self.cwd = cwd
        self.tierBadge = tierBadge
        self.startedAt = startedAt
        self.output = output
        self.exitCode = exitCode
        self.durationMs = durationMs
    }
}

public enum TerminalDisplayMode: String, CaseIterable, Sendable {
    case blocks = "Blocks"
    case classicTTY = "Classic TTY"
}

public struct TerminalTab: Identifiable, Equatable, Sendable {
    public let id: UUID
    public var title: String
    public var cwd: String
    public var env: [String: String]
    public var history: [String]
    public var blocks: [CommandBlock]
    public var ttyLines: [String]

    public init(
        id: UUID = UUID(),
        title: String,
        cwd: String,
        env: [String: String] = ["TERM": "xterm-256color", "SHELL": "/bin/xnush", "LANG": "en_US.UTF-8"],
        history: [String] = [],
        blocks: [CommandBlock] = [],
        ttyLines: [String] = []
    ) {
        self.id = id
        self.title = title
        self.cwd = cwd
        self.env = env
        self.history = history
        self.blocks = blocks
        self.ttyLines = ttyLines
    }

    public func toSnapshot() -> TerminalTabSnapshot {
        TerminalTabSnapshot(
            tabID: id.uuidString,
            cwd: cwd,
            env: env,
            history: history
        )
    }
}
