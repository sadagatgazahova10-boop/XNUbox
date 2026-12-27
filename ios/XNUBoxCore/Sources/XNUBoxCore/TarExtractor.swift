import Foundation

public struct TarEntry: Equatable, Sendable {
    public enum Kind: UInt8, Sendable {
        case regularFile = 0
        case hardLink = 1
        case symlink = 2
        case directory = 5
        case other = 255
    }

    public let path: String
    public let kind: Kind
    public let mode: Int
    public let size: Int
    public let linkTarget: String?
    public let data: Data
}

public enum TarError: LocalizedError, Equatable {
    case truncatedArchive
    case invalidHeader
    case pathTraversalDetected(String)
    case unsafeSymlinkTarget(path: String, target: String)

    public var errorDescription: String? {
        switch self {
        case .truncatedArchive:
            return "Обрезанный TAR-архив."
        case .invalidHeader:
            return "Повреждённый заголовок TAR (ожидался ustar/PAX)."
        case let .pathTraversalDetected(path):
            return "Блокировка path traversal в архиве: «\(path)»."
        case let .unsafeSymlinkTarget(path, target):
            return "Блокировка небезопасного symlink «\(path)» -> «\(target)»."
        }
    }
}

/// Строгий pure-Swift парсер и экстрактор TAR:
/// - `ustar` (POSIX.1-1988, prefix + name)
/// - `PAX` расширенные заголовки (`typeflag == 'x'` / `'g'`, ключи `path`, `linkpath`, `size`)
/// - GNU `LongName` (`'L'`) и `LongLink` (`'K'`)
/// - Директории, обычные файлы, symlinks и POSIX-права доступа
/// - Жёсткая защита от path traversal (`..`, ведущие слэши, NUL, выход symlink за корень)
public enum TarExtractor {
    private static let blockSize = 512

    public static func parse(_ tarData: Data) throws -> [TarEntry] {
        var entries: [TarEntry] = []
        var offset = 0
        var pendingPAX: [String: String] = [:]
        var globalPAX: [String: String] = [:]
        var pendingGNULongName: String?
        var pendingGNULongLink: String?

        while offset + blockSize <= tarData.count {
            let headerSlice = tarData[(tarData.startIndex + offset)..<(tarData.startIndex + offset + blockSize)]
            if headerSlice.allSatisfy({ $0 == 0 }) {
                break // Конец TAR (два нулевых блока).
            }

            let rawName = readCString(headerSlice, relStart: 0, length: 100)
            let modeStr = readCString(headerSlice, relStart: 100, length: 8)
            let sizeStr = readCString(headerSlice, relStart: 124, length: 12)
            let typeFlag = headerSlice[headerSlice.startIndex + 156]
            let rawLinkName = readCString(headerSlice, relStart: 157, length: 100)
            let ustarPrefix = readCString(headerSlice, relStart: 345, length: 155)

            let parsedSize = parseOctal(sizeStr)
            let mode = parseOctal(modeStr)
            let headerStart = offset
            offset += blockSize

            let effectiveSize = Int(pendingPAX["size"] ?? "") ?? parsedSize
            guard effectiveSize >= 0, offset + effectiveSize <= tarData.count else {
                throw TarError.truncatedArchive
            }

            let payload = Data(tarData[(tarData.startIndex + offset)..<(tarData.startIndex + offset + effectiveSize)])
            let padded = ((effectiveSize + blockSize - 1) / blockSize) * blockSize
            guard offset + padded <= tarData.count else {
                throw TarError.truncatedArchive
            }
            offset += padded

            // Расширенные заголовки PAX / GNU
            if typeFlag == UInt8(ascii: "x") {
                pendingPAX = parsePAXHeaders(payload)
                continue
            }
            if typeFlag == UInt8(ascii: "g") {
                globalPAX = parsePAXHeaders(payload)
                continue
            }
            if typeFlag == UInt8(ascii: "L") {
                pendingGNULongName = String(decoding: payload.prefix(while: { $0 != 0 }), as: UTF8.self)
                continue
            }
            if typeFlag == UInt8(ascii: "K") {
                pendingGNULongLink = String(decoding: payload.prefix(while: { $0 != 0 }), as: UTF8.self)
                continue
            }

            let basePath: String
            if let paxPath = pendingPAX["path"] {
                basePath = paxPath
            } else if let gnuName = pendingGNULongName {
                basePath = gnuName
            } else if !ustarPrefix.isEmpty {
                basePath = "\(ustarPrefix)/\(rawName)"
            } else {
                basePath = rawName
            }

            let linkPath = pendingPAX["linkpath"] ?? pendingGNULongLink ?? (rawLinkName.isEmpty ? nil : rawLinkName)
            let mergedMode = (mode > 0) ? mode : (typeFlag == UInt8(ascii: "5") ? 0o755 : 0o644)

            pendingPAX.removeAll()
            pendingGNULongName = nil
            pendingGNULongLink = nil
            _ = globalPAX
            _ = headerStart

            let kind: TarEntry.Kind
            switch typeFlag {
            case 0, UInt8(ascii: "0"): kind = .regularFile
            case UInt8(ascii: "1"): kind = .hardLink
            case UInt8(ascii: "2"): kind = .symlink
            case UInt8(ascii: "5"): kind = .directory
            default: kind = .other
            }

            if kind == .other { continue }
            entries.append(TarEntry(
                path: basePath,
                kind: kind,
                mode: mergedMode,
                size: effectiveSize,
                linkTarget: linkPath,
                data: payload
            ))
        }

        return entries
    }

    /// Проверяет относительный путь: запрещает `..`, ведущий `/`, NUL-байты и возвращает нормализованный путь.
    public static func sanitizeRelativePath(_ raw: String) throws -> String {
        if raw.contains("\0") {
            throw TarError.pathTraversalDetected(raw)
        }
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasPrefix("./") {
            trimmed.removeFirst(2)
        }
        if trimmed == "." || trimmed.isEmpty {
            return ""
        }
        if trimmed.hasPrefix("/") {
            // Внутри Debian data.tar.* иногда встречаются пути вида `/usr/bin/foo` — но `..` всегда запрещён.
            trimmed = String(trimmed.drop(while: { $0 == "/" }))
        }
        let components = trimmed.split(separator: "/", omittingEmptySubsequences: true)
        var clean: [String] = []
        for comp in components {
            if comp == ".." {
                throw TarError.pathTraversalDetected(raw)
            }
            if comp == "." {
                continue
            }
            clean.append(String(comp))
        }
        return clean.joined(separator: "/")
    }

    /// Безопасно распаковывает TAR в `destinationRoot` и возвращает список относительных путей созданных файлов.
    public static func extract(_ tarData: Data, to destinationRoot: URL) throws -> [String] {
        let fm = FileManager.default
        try fm.createDirectory(at: destinationRoot, withIntermediateDirectories: true)
        let rootURL = destinationRoot.standardizedFileURL
        let rootPath = rootURL.path

        let entries = try parse(tarData)
        var createdFiles: [String] = []

        for entry in entries {
            let relPath = try sanitizeRelativePath(entry.path)
            if relPath.isEmpty { continue }

            let targetURL = rootURL.appendingPathComponent(relPath).standardizedFileURL
            guard targetURL.path == rootPath || targetURL.path.hasPrefix(rootPath + "/") else {
                throw TarError.pathTraversalDetected(entry.path)
            }

            switch entry.kind {
            case .directory:
                try fm.createDirectory(at: targetURL, withIntermediateDirectories: true)
                try? fm.setAttributes([.posixPermissions: entry.mode & 0o777], ofItemAtPath: targetURL.path)

            case .regularFile:
                try fm.createDirectory(at: targetURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try entry.data.write(to: targetURL, options: [.atomic])
                try? fm.setAttributes([.posixPermissions: entry.mode & 0o777], ofItemAtPath: targetURL.path)
                createdFiles.append(relPath)

            case .symlink:
                guard let linkTarget = entry.linkTarget else { continue }
                if linkTarget.contains("\0") {
                    throw TarError.unsafeSymlinkTarget(path: entry.path, target: linkTarget)
                }
                // Проверяем, что относительный symlink не выпрыгивает за пределы destinationRoot.
                if linkTarget.hasPrefix("/") {
                    throw TarError.unsafeSymlinkTarget(path: entry.path, target: linkTarget)
                }
                let resolvedLink = targetURL.deletingLastPathComponent()
                    .appendingPathComponent(linkTarget)
                    .standardizedFileURL
                guard resolvedLink.path == rootPath || resolvedLink.path.hasPrefix(rootPath + "/") else {
                    throw TarError.unsafeSymlinkTarget(path: entry.path, target: linkTarget)
                }
                try fm.createDirectory(at: targetURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? fm.removeItem(at: targetURL)
                try fm.createSymbolicLink(atPath: targetURL.path, withDestinationPath: linkTarget)
                createdFiles.append(relPath)

            case .hardLink, .other:
                continue
            }
        }

        return createdFiles
    }

    private static func readCString(_ slice: Data.SubSequence, relStart: Int, length: Int) -> String {
        let start = slice.startIndex + relStart
        let end = min(slice.endIndex, start + length)
        let bytes = slice[start..<end].prefix(while: { $0 != 0 })
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func parseOctal(_ str: String) -> Int {
        let clean = str.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\0")))
        guard !clean.isEmpty else { return 0 }
        return Int(clean, radix: 8) ?? 0
    }

    private static func parsePAXHeaders(_ data: Data) -> [String: String] {
        var out: [String: String] = [:]
        let text = String(decoding: data, as: UTF8.self)
        var cursor = text.startIndex

        while cursor < text.endIndex {
            guard let spaceIdx = text[cursor...].firstIndex(of: " "),
                  let length = Int(text[cursor..<spaceIdx]), length > 0 else {
                break
            }
            let recordEnd = text.index(cursor, offsetBy: length, limitedBy: text.endIndex) ?? text.endIndex
            let recordStart = text.index(after: spaceIdx)
            guard recordStart < recordEnd else { break }
            let pair = String(text[recordStart..<recordEnd]).trimmingCharacters(in: CharacterSet(charactersIn: "\n"))
            if let eq = pair.firstIndex(of: "=") {
                let k = String(pair[..<eq])
                let v = String(pair[pair.index(after: eq)...])
                out[k] = v
            }
            cursor = recordEnd
        }
        return out
    }
}
