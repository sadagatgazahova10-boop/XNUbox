import Darwin
import Foundation
import XNUBoxIPC

/// Изолированный воркер пула Tier 2 (`XNUBoxWorker.appex`).
/// Подключается к хосту XNUBox по `AF_UNIX` `SOCK_STREAM` (App Group контейнер) и обслуживает
/// бинарный протокол `XNBX`: `spawn`, `stdinData`, `resize` (`SIGWINCH`), `signal` (`kill`), `heartbeat`, `exit`.
public final class WorkerExtensionHandler: NSObject, NSExtensionRequestHandling, @unchecked Sendable {
    private let channel = UnixSocketChannel(label: "io.xnubox.worker.ipc")
    private let stateLock = NSLock()
    private var activePID: Int32 = 0
    private var lastRows: UInt16 = 40
    private var lastCols: UInt16 = 120

    public func beginRequest(with context: NSExtensionContext) {
        let inputItems = context.inputItems as? [NSExtensionItem] ?? []
        let explicitPath = inputItems.first?.userInfo?["socketPath"] as? String
        let socketPath = explicitPath ?? UnixSocketChannel.resolveSocketURL().url.path

        let contextBox = ExtensionContextBox(context)
        channel.onFrame = { [weak self] frame in
            self?.handleFrame(frame)
        }
        channel.onDisconnect = { _ in
            contextBox.complete()
        }

        do {
            try channel.connect(to: socketPath)
            try channel.sendJSON(.heartbeat, WorkerExitPayload(pid: 0, exitCode: 0))
        } catch {
            let reply = NSExtensionItem()
            reply.userInfo = [
                "stderr": "XNUBoxWorker не смог подключиться к AF_UNIX сокету \(socketPath): \(error.localizedDescription)",
                "exitCode": Int32(127)
            ]
            context.completeRequest(returningItems: [reply], completionHandler: nil)
        }
    }

    private func handleFrame(_ frame: WorkerFrame) {
        switch frame.type {
        case .spawn:
            guard let req = try? frame.decodeJSON(WorkerSpawnPayload.self) else { return }
            stateLock.lock()
            activePID = req.pid
            lastRows = req.rows
            lastCols = req.cols
            stateLock.unlock()

            let paths = RuntimePaths()
            let candidateBin = paths.bin.appendingPathComponent(req.command)
            if FileManager.default.fileExists(atPath: candidateBin.path) {
                let res = DyldExecutor.loadAndInvoke(dylibURL: candidateBin, envOverrides: req.env)
                switch res {
                case let .success(code):
                    try? channel.sendJSON(.exit, WorkerExitPayload(pid: req.pid, exitCode: code))
                case let .failure(err):
                    try? channel.sendJSON(.stderrData, WorkerDataPayload(pid: req.pid, data: Data("\(err.localizedDescription)\n".utf8)))
                    try? channel.sendJSON(.exit, WorkerExitPayload(pid: req.pid, exitCode: 1))
                }
            } else {
                let msg = "XNUBoxWorker: бинарник «\(req.command)» отсутствует в \(candidateBin.path).\n"
                try? channel.sendJSON(.stderrData, WorkerDataPayload(pid: req.pid, data: Data(msg.utf8)))
                try? channel.sendJSON(.exit, WorkerExitPayload(pid: req.pid, exitCode: 127))
            }

        case .resize:
            if let r = try? frame.decodeJSON(WorkerResizePayload.self) {
                stateLock.lock()
                let matches = (r.pid == activePID)
                if matches {
                    lastRows = r.rows
                    lastCols = r.cols
                }
                stateLock.unlock()
                if matches {
                    _ = Darwin.kill(getpid(), SIGWINCH)
                }
            }

        case .signal:
            if let s = try? frame.decodeJSON(WorkerSignalPayload.self) {
                stateLock.lock()
                let matches = (s.pid == activePID)
                stateLock.unlock()
                if matches {
                    try? channel.sendJSON(.exit, WorkerExitPayload(pid: s.pid, exitCode: -s.signum, terminationSignal: s.signum))
                    channel.closeAll()
                }
            }

        case .heartbeat:
            stateLock.lock()
            let pid = activePID
            stateLock.unlock()
            try? channel.sendJSON(.heartbeat, WorkerExitPayload(pid: pid, exitCode: 0))

        case .stdinData, .stdoutData, .stderrData, .exit:
            break
        }
    }
}

private final class ExtensionContextBox: @unchecked Sendable {
    private let lock = NSLock()
    private weak var context: NSExtensionContext?
    private var completed = false

    init(_ context: NSExtensionContext) {
        self.context = context
    }

    func complete() {
        lock.lock()
        guard !completed, context != nil else {
            lock.unlock()
            return
        }
        completed = true
        lock.unlock()

        DispatchQueue.main.async { [self] in
            self.lock.lock()
            let ctx = self.context
            self.context = nil
            self.lock.unlock()
            ctx?.completeRequest(returningItems: [], completionHandler: nil)
        }
    }
}
