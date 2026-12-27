import Darwin
import Foundation

/// Обёртка non-blocking `AF_UNIX` `SOCK_STREAM` сокета с `SO_NOSIGPIPE` и `DispatchSourceRead`.
/// Защищает хост от SIGPIPE/падений при SIGSEGV или OOM внутри `XNUBoxWorker.appex`
/// и корректно освобождает FD/файл сокета при уходе в фон (`0xdead10cc`).
public final class UnixSocketChannel: @unchecked Sendable {
    public var onFrame: (@Sendable (WorkerFrame) -> Void)?
    public var onDisconnect: (@Sendable (WorkerIPCError) -> Void)?

    private let queue: DispatchQueue
    private let decoder = WorkerFrameDecoder()
    private let lock = NSLock()
    private var fd: Int32 = -1
    private var listenFD: Int32 = -1
    private var readSource: DispatchSourceRead?
    private var acceptSource: DispatchSourceRead?
    private var socketFilePath: String?

    public var isConnected: Bool {
        lock.lock()
        defer { lock.unlock() }
        return fd >= 0
    }

    public init(label: String = "io.xnubox.ipc.socket") {
        self.queue = DispatchQueue(label: label, qos: .userInitiated)
    }

    deinit {
        closeAll()
    }

    /// Разрешает путь сокета внутри общего App Group контейнера (`group.<bundleID>`),
    /// либо откатывается на `NSTemporaryDirectory()` (для тестов/локальной отладки без App Group).
    public static func resolveSocketURL(
        appGroupIdentifier: String? = nil,
        filename: String = "xnubox-worker.sock"
    ) -> (url: URL, usingAppGroup: Bool) {
        let bundleID = Bundle.main.bundleIdentifier ?? "io.xnubox.terminal"
        let groupID = appGroupIdentifier ?? "group.\(bundleID)"
        if let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupID) {
            return (container.appendingPathComponent(filename), true)
        }
        return (URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(filename), false)
    }

    public func startListening(at path: String) throws {
        closeAll()
        let sockAddr = try Self.makeSockAddr(path: path)
        _ = Darwin.unlink(path)

        let lfd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard lfd >= 0 else {
            throw WorkerIPCError.socketFailure("socket() errno=\(errno)")
        }
        Self.configureSocketFlags(lfd)

        var addr = sockAddr
        let bindRC = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(lfd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindRC == 0 else {
            let err = errno
            Darwin.close(lfd)
            throw WorkerIPCError.socketFailure("bind(\(path)) errno=\(err)")
        }
        guard Darwin.listen(lfd, 4) == 0 else {
            let err = errno
            Darwin.close(lfd)
            _ = Darwin.unlink(path)
            throw WorkerIPCError.socketFailure("listen() errno=\(err)")
        }

        lock.lock()
        self.listenFD = lfd
        self.socketFilePath = path
        lock.unlock()

        let source = DispatchSource.makeReadSource(fileDescriptor: lfd, queue: queue)
        source.setEventHandler { [weak self] in
            self?.handleAccept()
        }
        source.setCancelHandler { [lfd] in
            Darwin.close(lfd)
        }
        lock.lock()
        self.acceptSource = source
        lock.unlock()
        source.resume()
    }

    public func connect(to path: String) throws {
        closeAll()
        let sockAddr = try Self.makeSockAddr(path: path)

        let cfd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard cfd >= 0 else {
            throw WorkerIPCError.socketFailure("socket() errno=\(errno)")
        }
        Self.configureSocketFlags(cfd)

        var addr = sockAddr
        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(cfd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard rc == 0 || errno == EINPROGRESS else {
            let err = errno
            Darwin.close(cfd)
            throw WorkerIPCError.socketFailure("connect(\(path)) errno=\(err)")
        }

        attachClientDescriptor(cfd)
    }

    public func send(_ frame: WorkerFrame) throws {
        let encoded = try WorkerFrameCodec.encode(frame)
        try sendRaw(encoded)
    }

    public func sendJSON<T: Encodable>(_ type: WorkerMessageType, _ payload: T) throws {
        let encoded = try WorkerFrame.encodeJSON(type, payload)
        try sendRaw(encoded)
    }

    public func sendRaw(_ data: Data) throws {
        lock.lock()
        let activeFD = self.fd
        lock.unlock()
        guard activeFD >= 0 else {
            throw WorkerIPCError.peerDisconnected
        }

        var sent = 0
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            while sent < raw.count {
                let n = Darwin.send(activeFD, base.advanced(by: sent), raw.count - sent, 0)
                if n > 0 {
                    sent += n
                } else if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                    usleep(500)
                } else {
                    let err = errno
                    handlePeerDisconnect(WorkerIPCError.socketFailure("send() errno=\(err)"))
                    throw WorkerIPCError.peerDisconnected
                }
            }
        }
    }

    public func closeAll() {
        lock.lock()
        let rSrc = readSource
        let aSrc = acceptSource
        let cfd = fd
        let lfd = listenFD
        let path = socketFilePath
        readSource = nil
        acceptSource = nil
        fd = -1
        listenFD = -1
        socketFilePath = nil
        lock.unlock()

        if let rSrc {
            rSrc.cancel()
        } else if cfd >= 0 {
            Darwin.close(cfd)
        }
        if let aSrc {
            aSrc.cancel()
        } else if lfd >= 0 {
            Darwin.close(lfd)
        }
        if let path {
            _ = Darwin.unlink(path)
        }
        decoder.reset()
    }

    private func handleAccept() {
        lock.lock()
        let lfd = listenFD
        lock.unlock()
        guard lfd >= 0 else { return }

        let clientFD = Darwin.accept(lfd, nil, nil)
        guard clientFD >= 0 else { return }
        Self.configureSocketFlags(clientFD)
        attachClientDescriptor(clientFD)
    }

    private func attachClientDescriptor(_ clientFD: Int32) {
        lock.lock()
        if let old = readSource {
            old.cancel()
        } else if fd >= 0 {
            Darwin.close(fd)
        }
        fd = clientFD
        let source = DispatchSource.makeReadSource(fileDescriptor: clientFD, queue: queue)
        readSource = source
        lock.unlock()

        source.setEventHandler { [weak self] in
            self?.handleReadable(fd: clientFD)
        }
        source.setCancelHandler {
            Darwin.close(clientFD)
        }
        source.resume()
    }

    private func handleReadable(fd: Int32) {
        var chunk = [UInt8](repeating: 0, count: 16384)
        let n = Darwin.recv(fd, &chunk, chunk.count, 0)
        if n > 0 {
            let data = Data(chunk[0..<n])
            do {
                let frames = try decoder.appendAndDecode(data)
                for frame in frames {
                    onFrame?(frame)
                }
            } catch let err as WorkerIPCError {
                handlePeerDisconnect(err)
            } catch {
                handlePeerDisconnect(.socketFailure(error.localizedDescription))
            }
        } else if n == 0 {
            handlePeerDisconnect(.peerDisconnected)
        } else if errno != EAGAIN && errno != EWOULDBLOCK {
            let err = errno
            handlePeerDisconnect(.socketFailure("recv() errno=\(err)"))
        }
    }

    private func handlePeerDisconnect(_ reason: WorkerIPCError) {
        lock.lock()
        let rSrc = readSource
        let hadFD = fd >= 0
        readSource = nil
        fd = -1
        lock.unlock()
        rSrc?.cancel()
        decoder.reset()
        if hadFD {
            onDisconnect?(reason)
        }
    }

    private static func configureSocketFlags(_ socketFD: Int32) {
        var noSigPipe: Int32 = 1
        _ = Darwin.setsockopt(socketFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        let flags = Darwin.fcntl(socketFD, F_GETFL, 0)
        if flags >= 0 {
            _ = Darwin.fcntl(socketFD, F_SETFL, flags | O_NONBLOCK)
        }
    }

    private static func makeSockAddr(path: String) throws -> sockaddr_un {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(path.utf8) + [0]
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathBytes.count <= maxLen else {
            throw WorkerIPCError.socketPathTooLong(path)
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.copyBytes(from: pathBytes)
        }
        return addr
    }
}
