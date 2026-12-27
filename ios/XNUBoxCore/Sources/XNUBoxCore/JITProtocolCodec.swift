import Foundation

/// Состояния автомата встроенного JIT-подключения (Loopback -> TLS/RSD -> GDB RSP -> csops verification).
public enum JITAttachPhase: String, Equatable, Sendable {
    case idle = "idle"
    case checkingCSOps = "checking-csops"
    case connectingLoopback = "connecting-loopback"
    case negotiatingTLS = "negotiating-tls"
    case rsdHandshake = "rsd-handshake"
    case gdbNoAckMode = "gdb-QStartNoAckMode"
    case gdbAttaching = "gdb-vAttach"
    case gdbQueryStop = "gdb-?"
    case gdbDetaching = "gdb-D"
    case verifyingCSOps = "verifying-csops"
    case attached = "attached"
    case failed = "failed"
}

public enum GDBReply: Equatable, Sendable {
    case ack
    case nack
    case ok
    case packet(String)
    case stopSignal(UInt8)
    case errorCode(String)
    case invalidChecksum(expected: UInt8, actual: UInt8)
    case incomplete
}

/// Кодек GDB Remote Serial Protocol (RSP) для общения с `debugserver` поверх loopback/RSD.
public enum GDBRSPCodec {
    public static func checksum(_ body: String) -> UInt8 {
        var sum: UInt8 = 0
        for byte in body.utf8 {
            sum &+= byte
        }
        return sum
    }

    public static func encodePacket(_ command: String) -> Data {
        let sum = checksum(command)
        let framed = String(format: "$%@#%02x", command, sum)
        return Data(framed.utf8)
    }

    public static func encodeStartNoAckMode() -> Data { encodePacket("QStartNoAckMode") }
    public static func encodeAttach(pid: Int32) -> Data { encodePacket(String(format: "vAttach;%x", pid)) }
    public static func encodeQueryStopReason() -> Data { encodePacket("?") }
    public static func encodeDetach() -> Data { encodePacket("D") }

    public static func decodeReply(_ raw: Data, verifyChecksum: Bool = true) -> GDBReply {
        guard !raw.isEmpty else { return .incomplete }
        let bytes = Array(raw)
        if bytes[0] == UInt8(ascii: "+") { return .ack }
        if bytes[0] == UInt8(ascii: "-") { return .nack }

        guard let dollarIdx = bytes.firstIndex(of: UInt8(ascii: "$")),
              let hashIdx = bytes[(dollarIdx + 1)...].firstIndex(of: UInt8(ascii: "#")),
              hashIdx + 2 < bytes.count else {
            return .incomplete
        }

        let bodyBytes = Array(bytes[(dollarIdx + 1)..<hashIdx])
        let body = String(decoding: bodyBytes, as: UTF8.self)
        let hexStr = String(decoding: bytes[(hashIdx + 1)...(hashIdx + 2)], as: UTF8.self)
        if verifyChecksum, let expected = UInt8(hexStr, radix: 16) {
            let actual = checksum(body)
            if actual != expected {
                return .invalidChecksum(expected: expected, actual: actual)
            }
        }

        if body == "OK" { return .ok }
        if body.hasPrefix("E") {
            return .errorCode(String(body.dropFirst()))
        }
        if body.hasPrefix("S"), body.count >= 3, let sig = UInt8(body.dropFirst().prefix(2), radix: 16) {
            return .stopSignal(sig)
        }
        return .packet(body)
    }

    public static func describeError(_ code: String, txmEnabled: Bool) -> String {
        switch code.uppercased() {
        case "01", "EPERM":
            return "debugserver отклонил vAttach (\(code)): проверьте get-task-allow и доверие pairing-файла."
        case "08", "99":
            return txmEnabled
                ? "TXM (iOS 26/27) заблокировал операцию (\(code)): убедитесь, что debugserver/RSD активен через sing-box MT Loopback и поддерживается вашей версией ОС."
                : "debugserver вернул ошибку \(code)."
        default:
            return "debugserver вернул ошибку E\(code)."
        }
    }
}

/// Минимальный заголовок RemoteXPC / HTTP2-style framing для RSD-транспорта.
public struct RemoteXPCFrameHeader: Equatable, Sendable {
    public static let magic: UInt32 = 0x29B0_0B92
    public static let headerSize = 24

    public let flags: UInt32
    public let bodyLength: UInt64
    public let messageID: UInt64

    public init(flags: UInt32 = 0, bodyLength: UInt64, messageID: UInt64) {
        self.flags = flags
        self.bodyLength = bodyLength
        self.messageID = messageID
    }

    public func encode() -> Data {
        var out = Data(capacity: Self.headerSize)
        appendLE32(&out, Self.magic)
        appendLE32(&out, flags)
        appendLE64(&out, bodyLength)
        appendLE64(&out, messageID)
        return out
    }

    public static func decode(from data: Data) -> RemoteXPCFrameHeader? {
        guard data.count >= headerSize else { return nil }
        let magic = UInt32(littleEndian: data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 0, as: UInt32.self) })
        guard magic == Self.magic else { return nil }
        let flags = UInt32(littleEndian: data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self) })
        let len = UInt64(littleEndian: data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 8, as: UInt64.self) })
        let msgID = UInt64(littleEndian: data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 16, as: UInt64.self) })
        return RemoteXPCFrameHeader(flags: flags, bodyLength: len, messageID: msgID)
    }

    private func appendLE32(_ d: inout Data, _ v: UInt32) {
        d.append(contentsOf: withUnsafeBytes(of: v.littleEndian) { Array($0) })
    }
    private func appendLE64(_ d: inout Data, _ v: UInt64) {
        d.append(contentsOf: withUnsafeBytes(of: v.littleEndian) { Array($0) })
    }
}
