import CryptoKit
import Foundation
import Security

public struct X509CertificateMetadata: Equatable, Sendable {
    public let commonName: String?
    public let serialDER: Data
    public let issuerDER: Data
    public let notBefore: Date?
    public let notAfter: Date?

    public func isExpired(at date: Date = Date()) -> Bool {
        guard let notAfter else { return false }
        return date > notAfter
    }

    public func isNotYetValid(at date: Date = Date()) -> Bool {
        guard let notBefore else { return false }
        return date < notBefore
    }
}

public enum ASN1Error: LocalizedError, Equatable {
    case truncated
    case invalidLength
    case unexpectedTag(expected: UInt8, actual: UInt8)
    case invalidCertificate
    case invalidCMS
    case signingFailed(String)

    public var errorDescription: String? {
        switch self {
        case .truncated: return "ASN.1 DER: неожиданный конец буфера."
        case .invalidLength: return "ASN.1 DER: некорректная длина поля."
        case let .unexpectedTag(expected, actual):
            return String(format: "ASN.1 DER: ожидался тег 0x%02X, получен 0x%02X.", expected, actual)
        case .invalidCertificate: return "Не удалось разобрать X.509 DER сертификат."
        case .invalidCMS: return "Некорректный CMS/PKCS#7 контейнер."
        case let .signingFailed(msg): return "Ошибка криптоподписи SecKeyCreateSignature: \(msg)"
        }
    }
}

public struct DERNode: Sendable {
    public let tag: UInt8
    public let fullRange: Range<Int>
    public let contentRange: Range<Int>
    public let bytes: Data

    public var content: Data {
        Data(bytes[contentRange])
    }

    public var fullData: Data {
        Data(bytes[fullRange])
    }

    public static func parse(from data: Data, at offset: Int = 0) throws -> DERNode {
        let base = data.startIndex + offset
        guard base + 2 <= data.endIndex else { throw ASN1Error.truncated }
        let tag = data[base]
        let lenByte = data[base + 1]
        var cursor = base + 2
        var length = 0

        if (lenByte & 0x80) == 0 {
            length = Int(lenByte)
        } else {
            let count = Int(lenByte & 0x7F)
            guard count > 0, count <= 4, cursor + count <= data.endIndex else {
                throw ASN1Error.invalidLength
            }
            for i in 0..<count {
                length = (length << 8) | Int(data[cursor + i])
            }
            cursor += count
        }

        guard cursor + length <= data.endIndex else { throw ASN1Error.truncated }
        return DERNode(
            tag: tag,
            fullRange: base..<(cursor + length),
            contentRange: cursor..<(cursor + length),
            bytes: data
        )
    }

    public func children() throws -> [DERNode] {
        var list: [DERNode] = []
        var cursor = contentRange.lowerBound
        while cursor < contentRange.upperBound {
            let child = try DERNode.parse(from: bytes, at: cursor - bytes.startIndex)
            list.append(child)
            cursor = child.fullRange.upperBound
        }
        return list
    }
}

/// Чистый Swift ASN.1 DER парсер/кодировщик для iOS (обходит macOS-only `CMSEncoder` и `SecCertificateCopyValues`).
public enum ASN1DER {
    public static func parseX509Certificate(_ der: Data) throws -> X509CertificateMetadata {
        let root = try DERNode.parse(from: der)
        guard root.tag == 0x30 else { throw ASN1Error.invalidCertificate }
        let rootChildren = try root.children()
        guard let tbs = rootChildren.first, tbs.tag == 0x30 else {
            throw ASN1Error.invalidCertificate
        }

        let tbsChildren = try tbs.children()
        var idx = 0
        // Опциональное поле [0] version
        if idx < tbsChildren.count && tbsChildren[idx].tag == 0xA0 {
            idx += 1
        }
        guard idx + 4 < tbsChildren.count else { throw ASN1Error.invalidCertificate }

        let serialNode = tbsChildren[idx]
        let issuerNode = tbsChildren[idx + 2]
        let validityNode = tbsChildren[idx + 3]
        let subjectNode = tbsChildren[idx + 4]

        let validityChildren = try validityNode.children()
        let notBefore = validityChildren.count > 0 ? parseTime(validityChildren[0]) : nil
        let notAfter = validityChildren.count > 1 ? parseTime(validityChildren[1]) : nil
        let cn = extractCommonName(from: subjectNode)

        return X509CertificateMetadata(
            commonName: cn,
            serialDER: serialNode.fullData,
            issuerDER: issuerNode.fullData,
            notBefore: notBefore,
            notAfter: notAfter
        )
    }

    /// Проверяет, что `.mobileprovision` является валидным DER CMS `SignedData`, и извлекает внутренний XML plist.
    public static func extractProvisioningPlistFromCMS(_ cmsData: Data) throws -> Data {
        let root = try DERNode.parse(from: cmsData)
        guard root.tag == 0x30 else { throw ASN1Error.invalidCMS }
        let top = try root.children()
        guard top.count >= 2, top[0].tag == 0x06 else { throw ASN1Error.invalidCMS }

        // OID 1.2.840.113549.1.7.2 (id-signedData)
        let signedDataOID: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x07, 0x02]
        guard Array(top[0].content) == signedDataOID else {
            throw ASN1Error.invalidCMS
        }

        let explicit = top[1]
        guard explicit.tag == 0xA0, let signedData = try explicit.children().first, signedData.tag == 0x30 else {
            throw ASN1Error.invalidCMS
        }
        let sdChildren = try signedData.children()
        // SignedData: [version, digestAlgorithms, encapContentInfo, ...]
        guard sdChildren.count >= 3, sdChildren[2].tag == 0x30 else {
            throw ASN1Error.invalidCMS
        }
        let encap = try sdChildren[2].children()
        guard encap.count >= 2, encap[1].tag == 0xA0 else {
            throw ASN1Error.invalidCMS
        }
        let inner = try encap[1].children()
        guard let octet = inner.first, octet.tag == 0x04 else {
            throw ASN1Error.invalidCMS
        }
        return octet.content
    }

    /// Собирает настоящий RFC 5652 DER `SignedData` для `CSSLOT_SIGNATURESLOT` с подписью через `SecKeyCreateSignature`.
    public static func buildDetachedCMSSignedData(
        contentDigestSHA256: Data,
        certificateDER: Data,
        privateKey: SecKey
    ) throws -> Data {
        let certMeta = try parseX509Certificate(certificateDER)

        let oidData: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x07, 0x01]
        let oidSignedData: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x07, 0x02]
        let oidSHA256: [UInt8] = [0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x02, 0x01]
        let oidContentType: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x09, 0x03]
        let oidMessageDigest: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x09, 0x04]
        let oidSigningTime: [UInt8] = [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x09, 0x05]

        // Выбираем алгоритм подписи под тип ключа (RSA vs ECDSA).
        let keyAttrs = SecKeyCopyAttributes(privateKey) as? [String: Any]
        let keyType = keyAttrs?[kSecAttrKeyType as String] as? String
        let isEC = (keyType == (kSecAttrKeyTypeECSECPrimeRandom as String))

        let sigAlg: SecKeyAlgorithm = isEC
            ? .ecdsaSignatureMessageX962SHA256
            : .rsaSignatureMessagePKCS1v15SHA256
        let sigAlgOID: [UInt8] = isEC
            ? [0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x04, 0x03, 0x02] // ecdsa-with-SHA256
            : [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x0B] // sha256WithRSAEncryption

        let algSHA256 = sequence(oid(oidSHA256) + null())
        let sigAlgSeq = sequence(oid(sigAlgOID) + (isEC ? Data() : null()))

        // Signed attributes (для вычисления подписи кодируются как SET OF 0x31, внутри SignerInfo — [0] IMPLICIT 0xA0).
        let attrContentType = sequence(oid(oidContentType) + set(oid(oidData)))
        let attrSigningTime = sequence(oid(oidSigningTime) + set(utcTime(Date())))
        let attrDigest = sequence(oid(oidMessageDigest) + set(octetString(contentDigestSHA256)))

        // В RFC 5652 SET OF сортируется по DER-байтам.
        let sortedAttrs = [attrContentType, attrSigningTime, attrDigest].sorted { $0.lexicographicallyPrecedes($1) }
        let attrsBody = sortedAttrs.reduce(into: Data()) { $0.append($1) }
        let signedAttrsForHash = tlv(tag: 0x31, content: attrsBody)
        let signedAttrsInSignerInfo = tlv(tag: 0xA0, content: attrsBody)

        var cfErr: Unmanaged<CFError>?
        guard let sigCF = SecKeyCreateSignature(privateKey, sigAlg, signedAttrsForHash as CFData, &cfErr) else {
            let reason = cfErr?.takeRetainedValue().localizedDescription ?? "unknown SecKey error"
            throw ASN1Error.signingFailed(reason)
        }
        let signatureBytes = sigCF as Data

        let issuerAndSerial = sequence(certMeta.issuerDER + certMeta.serialDER)
        let signerInfo = sequence(
            integer(1) +
            issuerAndSerial +
            algSHA256 +
            signedAttrsInSignerInfo +
            sigAlgSeq +
            octetString(signatureBytes)
        )

        let signedData = sequence(
            integer(1) +
            set(algSHA256) +
            sequence(oid(oidData)) +
            tlv(tag: 0xA0, content: certificateDER) +
            set(signerInfo)
        )

        return sequence(oid(oidSignedData) + tlv(tag: 0xA0, content: signedData))
    }

    // MARK: - DER Builders

    public static func sequence(_ content: Data) -> Data { tlv(tag: 0x30, content: content) }
    public static func set(_ content: Data) -> Data { tlv(tag: 0x31, content: content) }
    public static func octetString(_ content: Data) -> Data { tlv(tag: 0x04, content: content) }
    public static func oid(_ bytes: [UInt8]) -> Data { tlv(tag: 0x06, content: Data(bytes)) }
    public static func null() -> Data { Data([0x05, 0x00]) }
    public static func integer(_ value: UInt8) -> Data { Data([0x02, 0x01, value]) }

    public static func utcTime(_ date: Date) -> Data {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.timeZone = TimeZone(secondsFromGMT: 0)
        fmt.dateFormat = "yyMMddHHmmss'Z'"
        return tlv(tag: 0x17, content: Data(fmt.string(from: date).utf8))
    }

    public static func tlv(tag: UInt8, content: Data) -> Data {
        var out = Data([tag])
        let len = content.count
        if len < 0x80 {
            out.append(UInt8(len))
        } else {
            var tmp = len
            var lenBytes: [UInt8] = []
            while tmp > 0 {
                lenBytes.insert(UInt8(tmp & 0xFF), at: 0)
                tmp >>= 8
            }
            out.append(0x80 | UInt8(lenBytes.count))
            out.append(contentsOf: lenBytes)
        }
        out.append(content)
        return out
    }

    // MARK: - Time & CN Helpers

    private static func parseTime(_ node: DERNode) -> Date? {
        let text = String(decoding: node.content, as: UTF8.self)
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.timeZone = TimeZone(secondsFromGMT: 0)
        if node.tag == 0x17 { // UTCTime
            fmt.dateFormat = "yyMMddHHmmss'Z'"
            return fmt.date(from: text)
        }
        if node.tag == 0x18 { // GeneralizedTime
            fmt.dateFormat = "yyyyMMddHHmmss'Z'"
            return fmt.date(from: text)
        }
        return nil
    }

    private static func extractCommonName(from nameNode: DERNode) -> String? {
        guard let rdns = try? nameNode.children() else { return nil }
        let cnOID: [UInt8] = [0x55, 0x04, 0x03]
        for rdn in rdns {
            guard let attrs = try? rdn.children() else { continue }
            for attr in attrs {
                guard let pair = try? attr.children(),
                      pair.count == 2,
                      pair[0].tag == 0x06,
                      Array(pair[0].content) == cnOID else {
                    continue
                }
                return String(decoding: pair[1].content, as: UTF8.self)
            }
        }
        return nil
    }
}
