import CryptoKit
import Foundation
import MachO
import Security

public struct MachOSignatureInspection: Equatable, Sendable {
    public let hasLoadCommand: Bool
    public let dataOffset: UInt32
    public let dataSize: UInt32
    public let superBlobMagic: UInt32?
    public let slotCount: Int
    public let hasCodeDirectory: Bool
    public let hasEntitlements: Bool
    public let hasCMSSignature: Bool
}

public enum MachOCodeSignerError: LocalizedError, Equatable {
    case invalidMachO
    case missingLinkEditSegment
    case insufficientHeaderSpace(needed: Int, available: Int)

    public var errorDescription: String? {
        switch self {
        case .invalidMachO:
            return "Подпись отменена: неверный заголовок 64-bit ARM64 Mach-O."
        case .missingLinkEditSegment:
            return "Подпись отменена: в Mach-O отсутствует сегмент __LINKEDIT."
        case let .insufficientHeaderSpace(needed, available):
            return "Недостаточно padding для добавления LC_CODE_SIGNATURE (нужно \(needed), свободно \(available))."
        }
    }
}

/// Настоящий локальный подписчик Mach-O / dylib:
/// - Формирует `CSMAGIC_EMBEDDED_SIGNATURE` (`SuperBlob`)
/// - Генерирует `CodeDirectory` v0x20400 с SHA-256 слотами страниц по 4 КиБ (+ special slot -5 для entitlements)
/// - Встраивает `CSSLOT_ENTITLEMENTS` (`0xFADE7171`)
/// - При наличии `SecKey` + DER `SecCertificate` добавляет `CSSLOT_SIGNATURESLOT` с настоящим RFC 5652 CMS `SignedData`
/// - Обновляет `LC_CODE_SIGNATURE` и `__LINKEDIT` (`filesize`, `vmsize`) прямо в бинарнике
public enum MachOCodeSigner {
    public static let csMagicEmbeddedSignature: UInt32 = 0xFADE_0CC0
    public static let csMagicCodeDirectory: UInt32 = 0xFADE_0C02
    public static let csMagicEntitlements: UInt32 = 0xFADE_7171
    public static let csMagicBlobWrapper: UInt32 = 0xFADE_0B01

    public static let csSlotCodeDirectory: UInt32 = 0
    public static let csSlotEntitlements: UInt32 = 5
    public static let csSlotCMSSignature: UInt32 = 0x0001_0000

    public static let csAdHoc: UInt32 = 0x0000_0002

    public static func signMachO(
        _ input: Data,
        identifier: String,
        teamID: String? = nil,
        entitlementsXML: Data? = nil,
        certificateDER: Data? = nil,
        privateKey: SecKey? = nil
    ) throws -> Data {
        guard input.count >= MemoryLayout<mach_header_64>.size else {
            throw MachOCodeSignerError.invalidMachO
        }
        var data = input
        var header = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 0, as: mach_header_64.self) }
        guard header.magic == MH_MAGIC_64, header.cputype == CPU_TYPE_ARM64 else {
            throw MachOCodeSignerError.invalidMachO
        }

        let headerSize = MemoryLayout<mach_header_64>.size
        guard headerSize + Int(header.sizeofcmds) <= data.count else {
            throw MachOCodeSignerError.invalidMachO
        }

        // 1. Находим __LINKEDIT, существующий LC_CODE_SIGNATURE и нижнюю границу данных (для вставки LC при отсутствии).
        var linkEditOffset: Int?
        var sigCmdOffset: Int?
        var oldSigDataOff: UInt32?
        var firstDataOffset = data.count

        var cursor = headerSize
        for _ in 0..<header.ncmds {
            guard cursor + MemoryLayout<load_command>.size <= data.count else { break }
            let lc = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: cursor, as: load_command.self) }
            let cmdSize = Int(lc.cmdsize)
            guard cmdSize >= MemoryLayout<load_command>.size, cursor + cmdSize <= headerSize + Int(header.sizeofcmds) else {
                throw MachOCodeSignerError.invalidMachO
            }

            if lc.cmd == UInt32(LC_SEGMENT_64), cmdSize >= MemoryLayout<segment_command_64>.size {
                let seg = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: cursor, as: segment_command_64.self) }
                let name = withUnsafeBytes(of: seg.segname) { raw in
                    String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self)
                }
                if name == "__LINKEDIT" {
                    linkEditOffset = cursor
                }
                if seg.filesize > 0 && seg.fileoff > 0 {
                    firstDataOffset = min(firstDataOffset, Int(seg.fileoff))
                }
            } else if lc.cmd == UInt32(LC_CODE_SIGNATURE), cmdSize >= MemoryLayout<linkedit_data_command>.size {
                let sig = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: cursor, as: linkedit_data_command.self) }
                sigCmdOffset = cursor
                oldSigDataOff = sig.dataoff
            }
            cursor += cmdSize
        }

        guard let leOffset = linkEditOffset else {
            throw MachOCodeSignerError.missingLinkEditSegment
        }

        // 2. Если уже была подпись — обрезаем её, оставляя чистый codeLimit (выровненный на 16 байт).
        if let oldOff = oldSigDataOff, oldOff > 0, Int(oldOff) <= data.count {
            data = Data(data.prefix(Int(oldOff)))
        }
        let padBytes = (16 - (data.count % 16)) % 16
        if padBytes > 0 {
            data.append(Data(repeating: 0, count: padBytes))
        }

        let codeLimit = data.count
        let sigCommandSize = MemoryLayout<linkedit_data_command>.size
        let resolvedSigCmdOffset: Int
        if let existingOffset = sigCmdOffset {
            resolvedSigCmdOffset = existingOffset
        } else {
            let needed = Int(header.sizeofcmds) + sigCommandSize
            let available = max(0, firstDataOffset - headerSize)
            guard needed <= available else {
                throw MachOCodeSignerError.insufficientHeaderSpace(needed: sigCommandSize, available: available - Int(header.sizeofcmds))
            }
            resolvedSigCmdOffset = headerSize + Int(header.sizeofcmds)
            header.ncmds += 1
            header.sizeofcmds += UInt32(sigCommandSize)
            data.withUnsafeMutableBytes { $0.storeBytes(of: header, toByteOffset: 0, as: mach_header_64.self) }
        }

        // Предварительно пишем placeholders для LC_CODE_SIGNATURE и __LINKEDIT? Нет — сначала считаем CodeDirectory по codeLimit!
        // Чтобы SHA-256 страниц покрывал актуальные заголовки, сначала резервируем место под SuperBlob и финально пересчитываем.
        let entitlementsBlob = entitlementsXML.map { buildEntitlementsBlob($0) }
        let isAdHoc = (certificateDER == nil || privateKey == nil)

        var placeholderCD = buildCodeDirectory(
            identifier: identifier,
            teamID: isAdHoc ? nil : teamID,
            flags: isAdHoc ? csAdHoc : 0,
            payload: data,
            entitlementsBlob: entitlementsBlob
        )
        var slots: [(UInt32, Data)] = [(csSlotCodeDirectory, placeholderCD)]
        if let entitlementsBlob {
            slots.append((csSlotEntitlements, entitlementsBlob))
        }

        var cmsBlob: Data?
        if let certDER = certificateDER, let key = privateKey {
            let cdDigest = Data(SHA256.hash(data: placeholderCD))
            let cmsDER = try ASN1DER.buildDetachedCMSSignedData(
                contentDigestSHA256: cdDigest,
                certificateDER: certDER,
                privateKey: key
            )
            let wrapped = buildBlobWrapper(cmsDER)
            cmsBlob = wrapped
            slots.append((csSlotCMSSignature, wrapped))
        }

        var superBlob = buildSuperBlob(slots: slots)
        let dataOff = UInt32(codeLimit)
        let dataSize = UInt32(superBlob.count)

        // Обновляем LC_CODE_SIGNATURE
        let sigCmd = linkedit_data_command(
            cmd: UInt32(LC_CODE_SIGNATURE),
            cmdsize: UInt32(sigCommandSize),
            dataoff: dataOff,
            datasize: dataSize
        )
        data.withUnsafeMutableBytes { $0.storeBytes(of: sigCmd, toByteOffset: resolvedSigCmdOffset, as: linkedit_data_command.self) }

        // Обновляем __LINKEDIT filesize и page-aligned vmsize (16 КиБ выравнивание для ARM64 iOS).
        var linkEdit = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: leOffset, as: segment_command_64.self) }
        let newTotalSize = codeLimit + superBlob.count
        let newFileSize = UInt64(max(0, newTotalSize - Int(linkEdit.fileoff)))
        let pageAlign: UInt64 = 16384
        linkEdit.filesize = newFileSize
        linkEdit.vmsize = ((newFileSize + pageAlign - 1) / pageAlign) * pageAlign
        data.withUnsafeMutableBytes { $0.storeBytes(of: linkEdit, toByteOffset: leOffset, as: segment_command_64.self) }

        // Пересчитываем CodeDirectory по уже обновлённому mach_header/LC_CODE_SIGNATURE/__LINKEDIT!
        placeholderCD = buildCodeDirectory(
            identifier: identifier,
            teamID: isAdHoc ? nil : teamID,
            flags: isAdHoc ? csAdHoc : 0,
            payload: data,
            entitlementsBlob: entitlementsBlob
        )
        var finalSlots: [(UInt32, Data)] = [(csSlotCodeDirectory, placeholderCD)]
        if let entitlementsBlob {
            finalSlots.append((csSlotEntitlements, entitlementsBlob))
        }
        if let certDER = certificateDER, let key = privateKey, cmsBlob != nil {
            let cdDigest = Data(SHA256.hash(data: placeholderCD))
            let cmsDER = try ASN1DER.buildDetachedCMSSignedData(
                contentDigestSHA256: cdDigest,
                certificateDER: certDER,
                privateKey: key
            )
            finalSlots.append((csSlotCMSSignature, buildBlobWrapper(cmsDER)))
        }

        superBlob = buildSuperBlob(slots: finalSlots)
        // Если финальный CMS слегка изменился по длине (DER integer/padding), корректируем datasize и __LINKEDIT.
        if superBlob.count != Int(dataSize) {
            let finalSigCmd = linkedit_data_command(
                cmd: UInt32(LC_CODE_SIGNATURE),
                cmdsize: UInt32(sigCommandSize),
                dataoff: dataOff,
                datasize: UInt32(superBlob.count)
            )
            data.withUnsafeMutableBytes { $0.storeBytes(of: finalSigCmd, toByteOffset: resolvedSigCmdOffset, as: linkedit_data_command.self) }
            let adjustedFileSize = UInt64(max(0, codeLimit + superBlob.count - Int(linkEdit.fileoff)))
            linkEdit.filesize = adjustedFileSize
            linkEdit.vmsize = ((adjustedFileSize + pageAlign - 1) / pageAlign) * pageAlign
            data.withUnsafeMutableBytes { $0.storeBytes(of: linkEdit, toByteOffset: leOffset, as: segment_command_64.self) }
        }

        data.append(superBlob)
        return data
    }

    public static func inspectSignature(_ data: Data) -> MachOSignatureInspection {
        guard data.count >= MemoryLayout<mach_header_64>.size else {
            return MachOSignatureInspection(hasLoadCommand: false, dataOffset: 0, dataSize: 0, superBlobMagic: nil, slotCount: 0, hasCodeDirectory: false, hasEntitlements: false, hasCMSSignature: false)
        }
        let header = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 0, as: mach_header_64.self) }
        guard header.magic == MH_MAGIC_64 else {
            return MachOSignatureInspection(hasLoadCommand: false, dataOffset: 0, dataSize: 0, superBlobMagic: nil, slotCount: 0, hasCodeDirectory: false, hasEntitlements: false, hasCMSSignature: false)
        }

        var cursor = MemoryLayout<mach_header_64>.size
        for _ in 0..<header.ncmds {
            guard cursor + MemoryLayout<load_command>.size <= data.count else { break }
            let lc = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: cursor, as: load_command.self) }
            if lc.cmd == UInt32(LC_CODE_SIGNATURE), cursor + MemoryLayout<linkedit_data_command>.size <= data.count {
                let sig = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: cursor, as: linkedit_data_command.self) }
                let off = Int(sig.dataoff)
                guard off + 12 <= data.count else {
                    return MachOSignatureInspection(hasLoadCommand: true, dataOffset: sig.dataoff, dataSize: sig.datasize, superBlobMagic: nil, slotCount: 0, hasCodeDirectory: false, hasEntitlements: false, hasCMSSignature: false)
                }
                let magic = readBE32(data, at: off)
                let count = Int(readBE32(data, at: off + 8))
                var hasCD = false
                var hasEnt = false
                var hasCMS = false
                for i in 0..<count {
                    let entryOff = off + 12 + i * 8
                    guard entryOff + 8 <= data.count else { break }
                    let slotType = readBE32(data, at: entryOff)
                    if slotType == csSlotCodeDirectory { hasCD = true }
                    if slotType == csSlotEntitlements { hasEnt = true }
                    if slotType == csSlotCMSSignature { hasCMS = true }
                }
                return MachOSignatureInspection(
                    hasLoadCommand: true,
                    dataOffset: sig.dataoff,
                    dataSize: sig.datasize,
                    superBlobMagic: magic,
                    slotCount: count,
                    hasCodeDirectory: hasCD,
                    hasEntitlements: hasEnt,
                    hasCMSSignature: hasCMS
                )
            }
            cursor += Int(lc.cmdsize)
        }
        return MachOSignatureInspection(hasLoadCommand: false, dataOffset: 0, dataSize: 0, superBlobMagic: nil, slotCount: 0, hasCodeDirectory: false, hasEntitlements: false, hasCMSSignature: false)
    }

    // MARK: - Blob Builders

    private static func buildCodeDirectory(
        identifier: String,
        teamID: String?,
        flags: UInt32,
        payload: Data,
        entitlementsBlob: Data?
    ) -> Data {
        let pageSize = 4096
        let nCodeSlots = max(1, (payload.count + pageSize - 1) / pageSize)
        let nSpecialSlots: UInt32 = entitlementsBlob == nil ? 0 : 5

        var specialHashes = Data()
        if let entitlementsBlob {
            // Слоты -5..-1: только -5 (entitlements) заполнен SHA-256, остальные (-4..-1) нули.
            specialHashes.append(contentsOf: SHA256.hash(data: entitlementsBlob))
            specialHashes.append(Data(repeating: 0, count: 32 * 4))
        }

        var codeHashes = Data()
        for idx in 0..<nCodeSlots {
            let start = idx * pageSize
            let end = min(payload.count, start + pageSize)
            codeHashes.append(contentsOf: SHA256.hash(data: payload[start..<end]))
        }

        let identData = Data(identifier.utf8) + Data([0])
        let teamData = teamID.map { Data($0.utf8) + Data([0]) } ?? Data()
        let headerSize = 52 // v0x20400: 44 базовых байта + scatterOffset (4) + teamOffset (4) = 52 байта
        let identOffset = headerSize
        let teamOffset = teamData.isEmpty ? 0 : (identOffset + identData.count)
        let hashOffset = identOffset + identData.count + teamData.count + specialHashes.count
        let totalLength = hashOffset + codeHashes.count

        var out = Data()
        appendBE32(&out, csMagicCodeDirectory)
        appendBE32(&out, UInt32(totalLength))
        appendBE32(&out, 0x0002_0400)
        appendBE32(&out, flags)
        appendBE32(&out, UInt32(hashOffset))
        appendBE32(&out, UInt32(identOffset))
        appendBE32(&out, nSpecialSlots)
        appendBE32(&out, UInt32(nCodeSlots))
        appendBE32(&out, UInt32(payload.count))
        out.append(32) // hashSize SHA-256
        out.append(2)  // hashType CS_HASHTYPE_SHA256
        out.append(0)  // platform
        out.append(12) // pageSize 2^12 = 4096
        appendBE32(&out, 0) // spare2
        appendBE32(&out, 0) // scatterOffset
        appendBE32(&out, UInt32(teamOffset))
        out.append(identData)
        out.append(teamData)
        out.append(specialHashes)
        out.append(codeHashes)
        return out
    }

    private static func buildEntitlementsBlob(_ xml: Data) -> Data {
        var out = Data()
        appendBE32(&out, csMagicEntitlements)
        appendBE32(&out, UInt32(8 + xml.count))
        out.append(xml)
        return out
    }

    private static func buildBlobWrapper(_ derCMS: Data) -> Data {
        var out = Data()
        appendBE32(&out, csMagicBlobWrapper)
        appendBE32(&out, UInt32(8 + derCMS.count))
        out.append(derCMS)
        return out
    }

    private static func buildSuperBlob(slots: [(UInt32, Data)]) -> Data {
        let indexSize = 12 + slots.count * 8
        var runningOffset = indexSize
        let totalLength = slots.reduce(indexSize) { $0 + $1.1.count }

        var out = Data()
        appendBE32(&out, csMagicEmbeddedSignature)
        appendBE32(&out, UInt32(totalLength))
        appendBE32(&out, UInt32(slots.count))

        for (slotType, blob) in slots {
            appendBE32(&out, slotType)
            appendBE32(&out, UInt32(runningOffset))
            runningOffset += blob.count
        }
        for (_, blob) in slots {
            out.append(blob)
        }
        return out
    }

    private static func appendBE32(_ data: inout Data, _ value: UInt32) {
        data.append(contentsOf: withUnsafeBytes(of: value.bigEndian) { Array($0) })
    }

    private static func readBE32(_ data: Data, at offset: Int) -> UInt32 {
        UInt32(bigEndian: data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self) })
    }
}
