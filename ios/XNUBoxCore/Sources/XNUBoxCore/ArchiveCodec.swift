import Foundation
import libzstd
import SWCompression

public enum ArchiveCompressionFormat: String, Sendable {
    case uncompressed
    case gzip
    case xz
    case lzma
    case bzip2
    case zstd
    case zip
}

public enum ArchiveCodecError: LocalizedError, Equatable {
    case unsupportedFormat(String)
    case zstdInitFailed
    case zstdDecodeFailed(String)
    case invalidZipEntryPath(String)
    case decompressionFailed(String)

    public var errorDescription: String? {
        switch self {
        case let .unsupportedFormat(name):
            return "Неподдерживаемый формат сжатия: \(name)"
        case .zstdInitFailed:
            return "Не удалось инициализировать ZSTD_DStream."
        case let .zstdDecodeFailed(msg):
            return "Ошибка декомпрессии Zstd: \(msg)"
        case let .invalidZipEntryPath(path):
            return "Небезопасный путь внутри ZIP-архива: \(path)"
        case let .decompressionFailed(msg):
            return "Ошибка декомпрессии: \(msg)"
        }
    }
}

/// Реальный кодек декомпрессии для `.deb` (`control.tar.*`, `data.tar.*`) и JDK (`.tar.gz`, `.tar.xz`, `.zip`):
/// - `gzip`, `xz`, `lzma`, `bzip2`, `zip` -> `SWCompression` (pure Swift 6)
/// - `zstd` -> официальный C `libzstd` (`ZSTD_decompressStream`)
public enum ArchiveCodec {
    public static func detectFormat(filename: String, data: Data) -> ArchiveCompressionFormat {
        let lower = filename.lowercased()
        if lower.hasSuffix(".gz") || lower.hasSuffix(".tgz") { return .gzip }
        if lower.hasSuffix(".xz") || lower.hasSuffix(".txz") { return .xz }
        if lower.hasSuffix(".lzma") { return .lzma }
        if lower.hasSuffix(".bz2") || lower.hasSuffix(".tbz2") { return .bzip2 }
        if lower.hasSuffix(".zst") || lower.hasSuffix(".tzst") { return .zstd }
        if lower.hasSuffix(".zip") { return .zip }
        if lower.hasSuffix(".tar") { return .uncompressed }

        // Проверка по magic bytes, если расширение отсутствует или нестандартно.
        if data.count >= 4 {
            let b0 = data[data.startIndex]
            let b1 = data[data.startIndex + 1]
            let b2 = data[data.startIndex + 2]
            let b3 = data[data.startIndex + 3]
            if b0 == 0x1F && b1 == 0x8B { return .gzip }
            if b0 == 0x28 && b1 == 0xB5 && b2 == 0x2F && b3 == 0xFD { return .zstd }
            if b0 == 0xFD && b1 == 0x37 && b2 == 0x7A && b3 == 0x58 { return .xz }
            if b0 == 0x42 && b1 == 0x5A && b2 == 0x68 { return .bzip2 }
            if b0 == 0x50 && b1 == 0x4B && b2 == 0x03 && b3 == 0x04 { return .zip }
        }
        return .uncompressed
    }

    public static func decompress(_ data: Data, filename: String) throws -> Data {
        let format = detectFormat(filename: filename, data: data)
        return try decompress(data, format: format)
    }

    public static func decompress(_ data: Data, format: ArchiveCompressionFormat) throws -> Data {
        do {
            switch format {
            case .uncompressed:
                return data
            case .gzip:
                return try GzipArchive.unarchive(archive: data)
            case .xz:
                return try XZArchive.unarchive(archive: data)
            case .lzma:
                return try LZMA.decompress(data: data)
            case .bzip2:
                return try BZip2.decompress(data: data)
            case .zstd:
                return try decompressZstdStream(data)
            case .zip:
                throw ArchiveCodecError.unsupportedFormat("zip (используйте extractZip)")
            }
        } catch let err as ArchiveCodecError {
            throw err
        } catch {
            throw ArchiveCodecError.decompressionFailed("\(format.rawValue): \(error.localizedDescription)")
        }
    }

    /// Потоковая декомпрессия Zstandard через официальный C API `libzstd`.
    public static func decompressZstdStream(_ input: Data) throws -> Data {
        guard let dstream = ZSTD_createDStream() else {
            throw ArchiveCodecError.zstdInitFailed
        }
        defer { ZSTD_freeDStream(dstream) }

        let initResult = ZSTD_initDStream(dstream)
        if ZSTD_isError(initResult) != 0 {
            let msg = String(cString: ZSTD_getErrorName(initResult))
            throw ArchiveCodecError.zstdDecodeFailed(msg)
        }

        let outChunkSize = max(ZSTD_DStreamOutSize(), 65536)
        var outBuffer = [UInt8](repeating: 0, count: outChunkSize)
        var result = Data()

        try input.withUnsafeBytes { rawIn in
            guard let inBase = rawIn.baseAddress else { return }
            var inState = ZSTD_inBuffer(src: inBase, size: rawIn.count, pos: 0)

            var lastReturn: Int = 0
            while inState.pos < inState.size || lastReturn > 0 {
                let prevInPos = inState.pos
                var produced = 0
                lastReturn = try outBuffer.withUnsafeMutableBytes { rawOut in
                    guard let outBase = rawOut.baseAddress else { return 0 }
                    var outState = ZSTD_outBuffer(dst: outBase, size: rawOut.count, pos: 0)
                    let ret = ZSTD_decompressStream(dstream, &outState, &inState)
                    if ZSTD_isError(ret) != 0 {
                        let msg = String(cString: ZSTD_getErrorName(ret))
                        throw ArchiveCodecError.zstdDecodeFailed(msg)
                    }
                    produced = outState.pos
                    if outState.pos > 0 {
                        result.append(outBase.assumingMemoryBound(to: UInt8.self), count: outState.pos)
                    }
                    return ret
                }
                if lastReturn > 0 && inState.pos == prevInPos && produced == 0 {
                    throw ArchiveCodecError.zstdDecodeFailed("Поток Zstd оборван (нет прогресса декомпрессии).")
                }
            }
        }

        return result
    }

    /// Безопасная распаковка `.zip` (например, пользовательского JDK `.zip`) с защитой от path traversal.
    public static func extractZip(_ data: Data, to destinationRoot: URL) throws -> [String] {
        let fm = FileManager.default
        try fm.createDirectory(at: destinationRoot, withIntermediateDirectories: true)
        let rootPath = destinationRoot.standardizedFileURL.path

        let entries = try ZipContainer.open(container: data)
        var extractedPaths: [String] = []

        for entry in entries {
            let relPath = try TarExtractor.sanitizeRelativePath(entry.info.name)
            if relPath.isEmpty { continue }

            let targetURL = destinationRoot.appendingPathComponent(relPath).standardizedFileURL
            guard targetURL.path == rootPath || targetURL.path.hasPrefix(rootPath + "/") else {
                throw ArchiveCodecError.invalidZipEntryPath(entry.info.name)
            }

            if entry.info.type == .directory {
                try fm.createDirectory(at: targetURL, withIntermediateDirectories: true)
            } else if entry.info.type == .regular, let payload = entry.data {
                try fm.createDirectory(at: targetURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try payload.write(to: targetURL, options: [.atomic])
                if let perms = entry.info.permissions {
                    try? fm.setAttributes([.posixPermissions: Int(perms.rawValue)], ofItemAtPath: targetURL.path)
                }
                extractedPaths.append(relPath)
            }
        }
        return extractedPaths
    }
}
