import Foundation
import MachO

public enum MachOPatcherError: LocalizedError, Equatable {
    case emptyBinary
    case unsupportedFormat(String)
    case noARM64Slice
    case truncatedHeader
    case insufficientHeaderPadding(needed: Int, available: Int)

    public var errorDescription: String? {
        switch self {
        case .emptyBinary:
            return "Пустой бинарный файл."
        case let .unsupportedFormat(detail):
            return "Неподдерживаемый формат Mach-O: \(detail)"
        case .noARM64Slice:
            return "В FAT-бинарнике не найден срез CPU_TYPE_ARM64."
        case .truncatedHeader:
            return "Повреждённый или обрезанный заголовок Mach-O."
        case let .insufficientHeaderPadding(needed, available):
            return "Недостаточно места в заголовке Mach-O для инъекции команды: нужно \(needed) байт, свободно \(available)."
        }
    }
}

public struct MachOPatchReport: Equatable, Sendable {
    public let extractedARM64FromFAT: Bool
    public let convertedExecuteToDylib: Bool
    public let patchedPageZero: Bool
    public let addedRPath: Bool
    public let injectedShimDylib: Bool
    public let strippedOldCodeSignature: Bool
    public let originalSize: Int
    public let patchedSize: Int
}

public struct MachOPatchResult: Sendable {
    public let data: Data
    public let report: MachOPatchReport
}

/// Патчер Mach-O для JIT-less запуска CLI-утилит через `dlopen()`:
/// - Извлекает ARM64 срез из FAT-бинарей
/// - Меняет MH_EXECUTE -> MH_DYLIB
/// - Перестраивает __PAGEZERO для загрузки в адресное пространство iOS-приложения
/// - Добавляет @rpath и инъецирует LC_LOAD_DYLIB @rpath/libxnushim.dylib
/// - Снимает старую LC_CODE_SIGNATURE перед локальной переподписью
public enum MachOPatcher {
    public static let defaultShimPath = "@rpath/libxnushim.dylib"
    public static let defaultRPath = "@executable_path/Frameworks"

    public static func patchForDLOpen(
        _ input: Data,
        shimPath: String = defaultShimPath,
        rpath: String = defaultRPath
    ) throws -> MachOPatchResult {
        guard !input.isEmpty else {
            throw MachOPatcherError.emptyBinary
        }

        let originalSize = input.count
        let extracted = try extractARM64SliceIfFAT(input)
        var data = extracted.0
        let fromFAT = extracted.1

        guard data.count >= MemoryLayout<mach_header_64>.size else {
            throw MachOPatcherError.truncatedHeader
        }

        let magic = readU32(data, at: 0)
        guard magic == MH_MAGIC_64 else {
            throw MachOPatcherError.unsupportedFormat(String(format: "magic 0x%08X (ожидался MH_MAGIC_64)", magic))
        }

        var header = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 0, as: mach_header_64.self) }
        guard header.cputype == CPU_TYPE_ARM64 else {
            throw MachOPatcherError.unsupportedFormat("cputype \(header.cputype) (ожидался CPU_TYPE_ARM64)")
        }

        let headerSize = MemoryLayout<mach_header_64>.size
        let commandsEnd = headerSize + Int(header.sizeofcmds)
        guard commandsEnd <= data.count else {
            throw MachOPatcherError.truncatedHeader
        }

        var convertedToDylib = false
        if header.filetype == UInt32(MH_EXECUTE) {
            header.filetype = UInt32(MH_DYLIB)
            header.flags |= UInt32(MH_NO_REEXPORTED_DYLIBS)
            convertedToDylib = true
        }

        var patchedPageZero = false
        var hasShim = false
        var hasRPath = false
        var strippedSig = false
        var firstSectionFileOffset = data.count

        var keptCommands: [Data] = []
        var cursor = headerSize
        for _ in 0..<header.ncmds {
            guard cursor + MemoryLayout<load_command>.size <= data.count else {
                throw MachOPatcherError.truncatedHeader
            }
            let lc = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: cursor, as: load_command.self) }
            let cmdSize = Int(lc.cmdsize)
            guard cmdSize >= MemoryLayout<load_command>.size, cursor + cmdSize <= commandsEnd else {
                throw MachOPatcherError.truncatedHeader
            }

            var cmdSlice = Data(data[cursor..<(cursor + cmdSize)])

            switch lc.cmd {
            case UInt32(LC_CODE_SIGNATURE):
                // Сбрасываем старую подпись — пересчитаем заново в SigningVault.
                strippedSig = true
                cursor += cmdSize
                continue

            case UInt32(LC_SEGMENT_64):
                if cmdSize >= MemoryLayout<segment_command_64>.size {
                    var seg = cmdSlice.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 0, as: segment_command_64.self) }
                    let name = segmentName(seg.segname)
                    if name == "__PAGEZERO" {
                        seg.vmaddr = 0
                        seg.vmsize = 0
                        seg.fileoff = 0
                        seg.filesize = 0
                        seg.maxprot = 0
                        seg.initprot = 0
                        cmdSlice.withUnsafeMutableBytes { $0.storeBytes(of: seg, toByteOffset: 0, as: segment_command_64.self) }
                        patchedPageZero = true
                    } else if seg.filesize > 0 && seg.fileoff > 0 {
                        firstSectionFileOffset = min(firstSectionFileOffset, Int(seg.fileoff))
                        // Также учитываем смещение первой секции, если указано внутри сегмента.
                        let secStride = MemoryLayout<section_64>.size
                        var secOff = MemoryLayout<segment_command_64>.size
                        for _ in 0..<seg.nsects {
                            if secOff + secStride <= cmdSlice.count {
                                let sec = cmdSlice.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: secOff, as: section_64.self) }
                                if sec.offset > 0 {
                                    firstSectionFileOffset = min(firstSectionFileOffset, Int(sec.offset))
                                }
                            }
                            secOff += secStride
                        }
                    }
                }

            case UInt32(LC_LOAD_DYLIB):
                if let str = readLCString(cmdSlice, structSize: MemoryLayout<dylib_command>.size), str == shimPath {
                    hasShim = true
                }

            case UInt32(LC_RPATH):
                if let str = readLCString(cmdSlice, structSize: MemoryLayout<rpath_command>.size), str == rpath {
                    hasRPath = true
                }

            default:
                break
            }

            keptCommands.append(cmdSlice)
            cursor += cmdSize
        }

        var addedRPath = false
        if !hasRPath {
            keptCommands.append(makeRPathCommand(rpath))
            addedRPath = true
        }

        var injectedShim = false
        if !hasShim {
            keptCommands.append(makeLoadDylibCommand(shimPath))
            injectedShim = true
        }

        let newCommandsBytes = keptCommands.reduce(into: Data()) { $0.append($1) }
        let availableSpace = max(0, firstSectionFileOffset - headerSize)
        guard newCommandsBytes.count <= availableSpace else {
            throw MachOPatcherError.insufficientHeaderPadding(needed: newCommandsBytes.count, available: availableSpace)
        }

        header.ncmds = UInt32(keptCommands.count)
        header.sizeofcmds = UInt32(newCommandsBytes.count)

        data.withUnsafeMutableBytes { $0.storeBytes(of: header, toByteOffset: 0, as: mach_header_64.self) }
        let replaceRange = headerSize..<(headerSize + newCommandsBytes.count)
        data.replaceSubrange(replaceRange, with: newCommandsBytes)

        // Зануляем остаток padding в области load commands.
        let padStart = headerSize + newCommandsBytes.count
        if padStart < commandsEnd {
            let zeros = Data(repeating: 0, count: commandsEnd - padStart)
            data.replaceSubrange(padStart..<commandsEnd, with: zeros)
        }

        let report = MachOPatchReport(
            extractedARM64FromFAT: fromFAT,
            convertedExecuteToDylib: convertedToDylib,
            patchedPageZero: patchedPageZero,
            addedRPath: addedRPath,
            injectedShimDylib: injectedShim,
            strippedOldCodeSignature: strippedSig,
            originalSize: originalSize,
            patchedSize: data.count
        )
        return MachOPatchResult(data: data, report: report)
    }

    private static func extractARM64SliceIfFAT(_ input: Data) throws -> (Data, Bool) {
        guard input.count >= MemoryLayout<fat_header>.size else {
            return (input, false)
        }
        let magic = readU32(input, at: 0)
        guard magic == FAT_MAGIC || magic == FAT_CIGAM else {
            return (input, false)
        }
        let fat = input.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 0, as: fat_header.self) }
        let nArch = Int(UInt32(bigEndian: fat.nfat_arch))
        let archSize = MemoryLayout<fat_arch>.size

        for idx in 0..<nArch {
            let off = MemoryLayout<fat_header>.size + idx * archSize
            guard off + archSize <= input.count else { break }
            let arch = input.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: off, as: fat_arch.self) }
            let cpuType = cpu_type_t(bitPattern: UInt32(bigEndian: UInt32(bitPattern: arch.cputype)))
            if cpuType == CPU_TYPE_ARM64 {
                let sliceOff = Int(UInt32(bigEndian: arch.offset))
                let sliceSize = Int(UInt32(bigEndian: arch.size))
                guard sliceOff + sliceSize <= input.count else {
                    throw MachOPatcherError.truncatedHeader
                }
                return (Data(input[sliceOff..<(sliceOff + sliceSize)]), true)
            }
        }
        throw MachOPatcherError.noARM64Slice
    }

    private static func readU32(_ data: Data, at offset: Int) -> UInt32 {
        data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self) }
    }

    private static func segmentName<T>(_ tuple: T) -> String {
        withUnsafeBytes(of: tuple) { raw in
            let bytes = raw.prefix { $0 != 0 }
            return String(decoding: bytes, as: UTF8.self)
        }
    }

    private static func readLCString(_ cmd: Data, structSize: Int) -> String? {
        guard cmd.count > structSize else { return nil }
        let strOffset = Int(readU32(cmd, at: MemoryLayout<load_command>.size))
        guard strOffset < cmd.count else { return nil }
        let slice = cmd[strOffset..<cmd.count].prefix { $0 != 0 }
        return String(decoding: slice, as: UTF8.self)
    }

    private static func makeRPathCommand(_ path: String) -> Data {
        let baseSize = MemoryLayout<rpath_command>.size
        let strBytes = Array(path.utf8) + [0]
        let total = align8(baseSize + strBytes.count)
        var out = Data(repeating: 0, count: total)
        let cmd = rpath_command(cmd: UInt32(LC_RPATH), cmdsize: UInt32(total), path: lc_str(offset: UInt32(baseSize)))
        out.withUnsafeMutableBytes { $0.storeBytes(of: cmd, toByteOffset: 0, as: rpath_command.self) }
        out.replaceSubrange(baseSize..<(baseSize + strBytes.count), with: strBytes)
        return out
    }

    private static func makeLoadDylibCommand(_ path: String) -> Data {
        let baseSize = MemoryLayout<dylib_command>.size
        let strBytes = Array(path.utf8) + [0]
        let total = align8(baseSize + strBytes.count)
        var out = Data(repeating: 0, count: total)
        let dylibInfo = dylib(
            name: lc_str(offset: UInt32(baseSize)),
            timestamp: 2,
            current_version: 0x0001_0000,
            compatibility_version: 0x0001_0000
        )
        let cmd = dylib_command(cmd: UInt32(LC_LOAD_DYLIB), cmdsize: UInt32(total), dylib: dylibInfo)
        out.withUnsafeMutableBytes { $0.storeBytes(of: cmd, toByteOffset: 0, as: dylib_command.self) }
        out.replaceSubrange(baseSize..<(baseSize + strBytes.count), with: strBytes)
        return out
    }

    private static func align8(_ value: Int) -> Int {
        (value + 7) & ~7
    }
}
