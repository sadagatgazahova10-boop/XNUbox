import Foundation

public enum WorkerMessageType: UInt16, Codable, Sendable {
    case spawn = 1
    case stdinData = 2
    case stdoutData = 3
    case stderrData = 4
    case resize = 5
    case signal = 6
    case heartbeat = 7
    case exit = 8
}

public struct WorkerSpawnPayload: Codable, Equatable, Sendable {
    public let pid: Int32
    public let command: String
    public let args: [String]
    public let env: [String: String]
    public let cwd: String
    public let rows: UInt16
    public let cols: UInt16
    public let maxHeapMB: Int?
    public let javaProfile: String?

    public init(
        pid: Int32,
        command: String,
        args: [String],
        env: [String: String],
        cwd: String,
        rows: UInt16 = 40,
        cols: UInt16 = 120,
        maxHeapMB: Int? = nil,
        javaProfile: String? = nil
    ) {
        self.pid = pid
        self.command = command
        self.args = args
        self.env = env
        self.cwd = cwd
        self.rows = rows
        self.cols = cols
        self.maxHeapMB = maxHeapMB
        self.javaProfile = javaProfile
    }
}

public struct WorkerDataPayload: Codable, Equatable, Sendable {
    public let pid: Int32
    public let data: Data
    public init(pid: Int32, data: Data) {
        self.pid = pid
        self.data = data
    }
}

public struct WorkerResizePayload: Codable, Equatable, Sendable {
    public let pid: Int32
    public let rows: UInt16
    public let cols: UInt16
    public init(pid: Int32, rows: UInt16, cols: UInt16) {
        self.pid = pid
        self.rows = rows
        self.cols = cols
    }
}

public struct WorkerSignalPayload: Codable, Equatable, Sendable {
    public let pid: Int32
    public let signum: Int32
    public init(pid: Int32, signum: Int32) {
        self.pid = pid
        self.signum = signum
    }
}

public struct WorkerExitPayload: Codable, Equatable, Sendable {
    public let pid: Int32
    public let exitCode: Int32
    public let terminationSignal: Int32
    public init(pid: Int32, exitCode: Int32, terminationSignal: Int32 = 0) {
        self.pid = pid
        self.exitCode = exitCode
        self.terminationSignal = terminationSignal
    }
}

public struct WorkerFrame: Equatable, Sendable {
    public let type: WorkerMessageType
    public let payload: Data

    public init(type: WorkerMessageType, payload: Data = Data()) {
        self.type = type
        self.payload = payload
    }

    public static func encodeJSON<T: Encodable>(_ type: WorkerMessageType, _ value: T) throws -> Data {
        let json = try JSONEncoder().encode(value)
        return try WorkerFrameCodec.encode(WorkerFrame(type: type, payload: json))
    }

    public func decodeJSON<T: Decodable>(_ type: T.Type) throws -> T {
        try JSONDecoder().decode(T.self, from: payload)
    }
}

public enum WorkerIPCError: LocalizedError, Equatable {
    case invalidMagic
    case unsupportedVersion(UInt16)
    case unknownMessageType(UInt16)
    case payloadTooLarge(UInt32)
    case socketPathTooLong(String)
    case socketFailure(String)
    case peerDisconnected

    public var errorDescription: String? {
        switch self {
        case .invalidMagic:
            return "IPC: неверная сигнатура кадра (ожидалось XNBX)."
        case let .unsupportedVersion(v):
            return "IPC: неподдерживаемая версия протокола \(v)."
        case let .unknownMessageType(t):
            return "IPC: неизвестный тип сообщения \(t)."
        case let .payloadTooLarge(len):
            return "IPC: превышен лимит размера кадра (\(len) байт)."
        case let .socketPathTooLong(path):
            return "IPC: путь AF_UNIX сокета превышает sun_path (104 байта): \(path)"
        case let .socketFailure(msg):
            return "IPC AF_UNIX ошибка: \(msg)"
        case .peerDisconnected:
            return "Воркер XNUBoxWorker отключился (возможен SIGSEGV/OOM/Jetsam)."
        }
    }
}

/// Бинарный length-prefixed кодек кадров для `AF_UNIX` сокета:
/// `[4B magic "XNBX"][2B version BE=1][2B messageType BE][4B payloadLength BE][payload...]`
public enum WorkerFrameCodec {
    public static let magic: [UInt8] = [0x58, 0x4E, 0x42, 0x58] // "XNBX"
    public static let protocolVersion: UInt16 = 1
    public static let headerSize = 12
    public static let maxPayloadBytes: UInt32 = 4 * 1024 * 1024 // 4 MiB

    public static func encode(_ frame: WorkerFrame) throws -> Data {
        let len = UInt32(frame.payload.count)
        guard len <= maxPayloadBytes else {
            throw WorkerIPCError.payloadTooLarge(len)
        }
        var out = Data(capacity: headerSize + frame.payload.count)
        out.append(contentsOf: magic)
        appendBE16(&out, protocolVersion)
        appendBE16(&out, frame.type.rawValue)
        appendBE32(&out, len)
        out.append(frame.payload)
        return out
    }

    private static func appendBE16(_ data: inout Data, _ v: UInt16) {
        data.append(contentsOf: withUnsafeBytes(of: v.bigEndian) { Array($0) })
    }

    private static func appendBE32(_ data: inout Data, _ v: UInt32) {
        data.append(contentsOf: withUnsafeBytes(of: v.bigEndian) { Array($0) })
    }
}

/// Потоковый декодер с буферизацией неполных и склеенных TCP/AF_UNIX пакетов.
public final class WorkerFrameDecoder: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = Data()

    public init() {}

    public func appendAndDecode(_ chunk: Data) throws -> [WorkerFrame] {
        lock.lock()
        defer { lock.unlock() }

        buffer.append(chunk)
        var frames: [WorkerFrame] = []

        while buffer.count >= WorkerFrameCodec.headerSize {
            let start = buffer.startIndex
            let m0 = buffer[start]
            let m1 = buffer[start + 1]
            let m2 = buffer[start + 2]
            let m3 = buffer[start + 3]
            guard [m0, m1, m2, m3] == WorkerFrameCodec.magic else {
                buffer.removeAll()
                throw WorkerIPCError.invalidMagic
            }

            let ver = UInt16(bigEndian: buffer.withUnsafeBytes {
                $0.loadUnaligned(fromByteOffset: 4, as: UInt16.self)
            })
            guard ver == WorkerFrameCodec.protocolVersion else {
                buffer.removeAll()
                throw WorkerIPCError.unsupportedVersion(ver)
            }

            let rawType = UInt16(bigEndian: buffer.withUnsafeBytes {
                $0.loadUnaligned(fromByteOffset: 6, as: UInt16.self)
            })
            guard let msgType = WorkerMessageType(rawValue: rawType) else {
                buffer.removeAll()
                throw WorkerIPCError.unknownMessageType(rawType)
            }

            let payloadLen = UInt32(bigEndian: buffer.withUnsafeBytes {
                $0.loadUnaligned(fromByteOffset: 8, as: UInt32.self)
            })
            guard payloadLen <= WorkerFrameCodec.maxPayloadBytes else {
                buffer.removeAll()
                throw WorkerIPCError.payloadTooLarge(payloadLen)
            }

            let totalNeeded = WorkerFrameCodec.headerSize + Int(payloadLen)
            guard buffer.count >= totalNeeded else {
                break // Ждём оставшиеся байты кадра.
            }

            let payloadStart = start + WorkerFrameCodec.headerSize
            let payloadEnd = payloadStart + Int(payloadLen)
            let payload = Data(buffer[payloadStart..<payloadEnd])
            frames.append(WorkerFrame(type: msgType, payload: payload))

            buffer.removeFirst(totalNeeded)
        }

        return frames
    }

    public func reset() {
        lock.lock()
        buffer.removeAll()
        lock.unlock()
    }
}
