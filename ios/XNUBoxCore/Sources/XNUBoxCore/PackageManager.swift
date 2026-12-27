import CryptoKit
import Foundation
import MachO
import XNUBoxBackground

public struct DebPackageMetadata: Identifiable, Codable, Equatable, Sendable {
    public var id: String { "\(name)-\(version)-\(architecture)" }
    public let name: String
    public let version: String
    public let architecture: String
    public let depends: [String]
    public let filename: String
    public let sizeBytes: Int64
    public let sha256: String?
    public let description: String
}

public struct InstalledDebPackage: Identifiable, Codable, Equatable, Sendable {
    public var id: String { name }
    public let name: String
    public let version: String
    public let architecture: String
    public let installedAt: Date
    public let installedFiles: [String]
    public let patchedBinaries: [String]
    public let signCacheSHA256: String?
    public let patchSummary: String
}

public struct ArArchiveMember: Equatable, Sendable {
    public let name: String
    public let size: Int
    public let data: Data
}

public enum DebArchiveError: LocalizedError, Equatable {
    case invalidArMagic
    case truncatedMember
    case missingDataTar
    case sha256Mismatch(expected: String, actual: String)
    case networkFailure(String)
    case missingPackage(String)

    public var errorDescription: String? {
        switch self {
        case .invalidArMagic:
            return "Некорректный .deb: ожидалась сигнатура Debian ar (!<arch>\\n)."
        case .truncatedMember:
            return "Обрезанный элемент внутри .deb архива."
        case .missingDataTar:
            return "В .deb отсутствует архив data.tar.*"
        case let .sha256Mismatch(expected, actual):
            return "Контрольная сумма SHA-256 не совпала (ожидалось \(expected.prefix(12))…, получено \(actual.prefix(12))…)."
        case let .networkFailure(detail):
            return "Ошибка загрузки репозитория: \(detail)"
        case let .missingPackage(name):
            return "Пакет «\(name)» не найден в индексе."
        }
    }
}

public enum DebPipelineStage: String, Sendable {
    case idle = "Ожидание"
    case downloading = "1/5 Загрузка .deb (background URLSession)"
    case extractingControl = "2/5 Распаковка control.tar.*"
    case extractingData = "3/5 Распаковка data.tar.* (ustar/PAX + traversal guard)"
    case patching = "4/5 MachOPatcher (MH_DYLIB + libxnushim)"
    case signing = "5/5 SigningVault (CodeDirectory/CMS + hash-cache)"
    case completed = "Готово"
    case failed = "Ошибка"
}

/// Пакетный менеджер `pkg` под базу Procursus ARM64:
/// `ar` -> `control.tar.*` + `data.tar.*` (gzip / xz / lzma / bz2 / zstd) -> `TarExtractor`
/// (ustar / PAX / GNU LongName / symlinks / path traversal guard) -> `MachOPatcher`
/// -> `SigningVault` (CodeDirectory + CMS + SHA-256 кэш) -> безопасное удаление `uninstall`.
@MainActor
public final class PackageManager: ObservableObject {
    @Published public var repositoryBaseURL: String = "https://apt.procurs.us"
    @Published public var distributionPath: String = "dists/iphoneos-arm64/1800/main/binary-iphoneos-arm64/Packages"
    @Published public private(set) var index: [DebPackageMetadata] = []
    @Published public private(set) var installed: [InstalledDebPackage] = []
    @Published public private(set) var currentStage: DebPipelineStage = .idle
    @Published public private(set) var statusMessage: String?

    private let paths: RuntimePaths
    private let signingVault: SigningVault
    private let backgroundDownloads: BackgroundPackageDownloader?

    public init(
        paths: RuntimePaths? = nil,
        signingVault: SigningVault? = nil,
        backgroundDownloads: BackgroundPackageDownloader? = nil
    ) {
        let resolvedPaths = paths ?? RuntimePaths()
        self.paths = resolvedPaths
        self.signingVault = signingVault ?? SigningVault(paths: resolvedPaths)
        self.backgroundDownloads = backgroundDownloads
        loadInstalled()
    }

    public var fullPackagesIndexURL: URL? {
        let base = repositoryBaseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let dist = distributionPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return URL(string: "\(base)/\(dist)")
    }

    public func refreshIndex() async {
        guard let url = fullPackagesIndexURL else {
            currentStage = .failed
            statusMessage = "Некорректный URL репозитория."
            return
        }
        statusMessage = "Загрузка \(url.absoluteString)…"
        do {
            let (data, response) = try await URLSession.shared.data(from: url)
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                throw DebArchiveError.networkFailure("HTTP \(http.statusCode)")
            }
            let text = String(decoding: data, as: UTF8.self)
            index = Self.parseDebianPackagesIndex(text)
            currentStage = .completed
            statusMessage = "Загружено пакетов: \(index.count)"
        } catch {
            currentStage = .failed
            statusMessage = "Не удалось обновить индекс Procursus: \(error.localizedDescription)"
        }
    }

    public func installLocalDeb(from url: URL, packageNameOverride: String? = nil) async throws -> InstalledDebPackage {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        let data = try Data(contentsOf: url)
        return try await installDebData(
            data,
            fallbackName: packageNameOverride ?? url.deletingPathExtension().lastPathComponent,
            fallbackVersion: "local",
            fallbackArch: "iphoneos-arm64",
            expectedSHA256: nil
        )
    }

    public func installFromIndex(name: String) async throws -> InstalledDebPackage {
        guard let meta = index.first(where: { $0.name == name }) else {
            throw DebArchiveError.missingPackage(name)
        }
        let base = repositoryBaseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: "\(base)/\(meta.filename)") else {
            throw DebArchiveError.networkFailure("Некорректный путь файла \(meta.filename)")
        }

        currentStage = .downloading
        statusMessage = "Загрузка \(meta.name) (\(meta.version))…"
        backgroundDownloads?.enqueueDownload(from: url, packageName: "pkg-\(meta.name)-\(meta.version).deb")
        let (data, response) = try await URLSession.shared.data(from: url)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw DebArchiveError.networkFailure("HTTP \(http.statusCode)")
        }

        return try await installDebData(
            data,
            fallbackName: meta.name,
            fallbackVersion: meta.version,
            fallbackArch: meta.architecture,
            expectedSHA256: meta.sha256
        )
    }

    public func installDebData(
        _ debData: Data,
        fallbackName: String,
        fallbackVersion: String = "1.0",
        fallbackArch: String = "iphoneos-arm64",
        expectedSHA256: String? = nil
    ) async throws -> InstalledDebPackage {
        try paths.ensureDirectories()

        if let expected = expectedSHA256?.lowercased(), !expected.isEmpty {
            let actual = signingVault.computeSHA256(for: debData)
            guard actual == expected else {
                currentStage = .failed
                throw DebArchiveError.sha256Mismatch(expected: expected, actual: actual)
            }
        }

        let members = try Self.parseArArchive(debData)

        // 1. Распаковка control.tar.* для чтения метаданных пакета.
        var pkgName = fallbackName
        var pkgVersion = fallbackVersion
        var pkgArch = fallbackArch
        if let controlMember = members.first(where: { $0.name.hasPrefix("control.tar") }) {
            currentStage = .extractingControl
            let controlTar = try ArchiveCodec.decompress(controlMember.data, filename: controlMember.name)
            let entries = try TarExtractor.parse(controlTar)
            if let controlEntry = entries.first(where: { $0.path.hasSuffix("control") }) {
                let text = String(decoding: controlEntry.data, as: UTF8.self)
                let fields = Self.parseDebianStanza(text)
                if let n = fields["Package"], !n.isEmpty { pkgName = n }
                if let v = fields["Version"], !v.isEmpty { pkgVersion = v }
                if let a = fields["Architecture"], !a.isEmpty { pkgArch = a }
            }
        }

        // 2. Распаковка data.tar.* в rootfs с жёсткой защитой от path traversal.
        guard let dataMember = members.first(where: { $0.name.hasPrefix("data.tar") }) else {
            currentStage = .failed
            throw DebArchiveError.missingDataTar
        }
        currentStage = .extractingData
        let dataTar = try ArchiveCodec.decompress(dataMember.data, filename: dataMember.name)
        let extractedFiles = try TarExtractor.extract(dataTar, to: paths.rootfs)

        // 3. Поиск и патч/подпись всех Mach-O/.dylib бинарей внутри распакованных файлов.
        currentStage = .patching
        var patchedBinaries: [String] = []
        var lastSignHash: String?
        var cacheHits = 0
        let fm = FileManager.default
        let rootPath = paths.rootfs.standardizedFileURL.path

        for relPath in extractedFiles {
            let fileURL = paths.rootfs.appendingPathComponent(relPath).standardizedFileURL
            guard fileURL.path.hasPrefix(rootPath + "/") else { continue }
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: fileURL.path, isDirectory: &isDir), !isDir.boolValue else { continue }
            guard let raw = try? Data(contentsOf: fileURL), Self.isMachOBinary(raw) else { continue }

            let patchedData: Data
            if let patchRes = try? MachOPatcher.patchForDLOpen(raw) {
                patchedData = patchRes.data
            } else {
                patchedData = raw
            }

            currentStage = .signing
            let ident = "io.xnubox.pkg.\(pkgName).\(fileURL.lastPathComponent)"
            let (entry, hit, signed) = try signingVault.signAndCache(
                binaryData: patchedData,
                identifier: ident,
                targetPath: fileURL.path
            )
            if hit { cacheHits += 1 }
            try signed.write(to: fileURL, options: [.atomic])
            lastSignHash = entry.sha256
            patchedBinaries.append(relPath)
        }
        _ = fm

        let cachedDebURL = paths.cacheDeb.appendingPathComponent("\(pkgName)_\(pkgVersion).deb")
        try? debData.write(to: cachedDebURL, options: [.atomic])

        let summary = "files=\(extractedFiles.count), machO=\(patchedBinaries.count), cacheHits=\(cacheHits), codec=\(dataMember.name)"
        let record = InstalledDebPackage(
            name: pkgName,
            version: pkgVersion,
            architecture: pkgArch,
            installedAt: Date(),
            installedFiles: extractedFiles,
            patchedBinaries: patchedBinaries,
            signCacheSHA256: lastSignHash ?? signingVault.computeSHA256(for: debData),
            patchSummary: summary
        )
        installed.removeAll { $0.name == pkgName }
        installed.insert(record, at: 0)
        persistInstalled()

        currentStage = .completed
        statusMessage = "Установлен \(pkgName) \(pkgVersion) (\(summary))"
        return record
    }

    /// Безопасное удаление пакета с защитой от path traversal (`..`).
    public func uninstall(name: String) throws -> Int {
        guard let pkg = installed.first(where: { $0.name == name }) else {
            throw DebArchiveError.missingPackage(name)
        }
        let fm = FileManager.default
        let rootURL = paths.rootfs.standardizedFileURL
        let rootPath = rootURL.path
        var removed = 0

        for rel in pkg.installedFiles {
            let safeRel = try TarExtractor.sanitizeRelativePath(rel)
            if safeRel.isEmpty { continue }
            let target = rootURL.appendingPathComponent(safeRel).standardizedFileURL
            guard target.path.hasPrefix(rootPath + "/") else {
                throw TarError.pathTraversalDetected(rel)
            }
            if fm.fileExists(atPath: target.path) {
                try? fm.removeItem(at: target)
                removed += 1
            }
        }

        installed.removeAll { $0.name == name }
        persistInstalled()
        statusMessage = "Удалён \(name) (файлов: \(removed))."
        return removed
    }

    public func search(_ query: String) -> [DebPackageMetadata] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return index }
        return index.filter {
            $0.name.lowercased().contains(trimmed) || $0.description.lowercased().contains(trimmed)
        }
    }

    public func handleCLICommand(_ args: [String]) async -> String {
        let sub = args.first?.lowercased() ?? "list"
        switch sub {
        case "update":
            await refreshIndex()
            return statusMessage ?? "Готово"
        case "list":
            if installed.isEmpty {
                return "Установленных пакетов нет. Индекс Procursus: \(index.count) записей. Команды: pkg update | search <q> | install <name> | remove <name> | resign"
            }
            return installed.map { "\($0.name) (\($0.version)) — \($0.patchSummary)" }.joined(separator: "\n")
        case "search":
            let q = args.dropFirst().joined(separator: " ")
            let matches = search(q).prefix(20)
            if matches.isEmpty { return "Ничего не найдено по запросу «\(q)»." }
            return matches.map { "\($0.name) \($0.version) [\($0.architecture)] — \($0.description)" }.joined(separator: "\n")
        case "install":
            guard let name = args.dropFirst().first else {
                return "Использование: pkg install <package>"
            }
            do {
                let rec = try await installFromIndex(name: name)
                return "Установлен \(rec.name) \(rec.version): \(rec.patchSummary)"
            } catch {
                return "pkg install error: \(error.localizedDescription)"
            }
        case "remove", "uninstall":
            guard let name = args.dropFirst().first else {
                return "Использование: pkg remove <package>"
            }
            do {
                let count = try uninstall(name: name)
                return "Удалён \(name) (файлов: \(count))."
            } catch {
                return "pkg remove error: \(error.localizedDescription)"
            }
        case "resign":
            let res = signingVault.resignAllCachedBinaries()
            return "Переподписано: \(res.resigned), ошибок: \(res.failed)."
        default:
            return "Команды pkg: update | list | search <q> | install <name> | remove <name> | resign"
        }
    }

    public static func isMachOBinary(_ data: Data) -> Bool {
        guard data.count >= 4 else { return false }
        let magic = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 0, as: UInt32.self) }
        return magic == MH_MAGIC_64 || magic == FAT_MAGIC || magic == FAT_CIGAM
    }

    public static func parseDebianPackagesIndex(_ content: String) -> [DebPackageMetadata] {
        let blocks = content.components(separatedBy: "\n\n")
        var results: [DebPackageMetadata] = []
        results.reserveCapacity(blocks.count)

        for block in blocks {
            let fields = parseDebianStanza(block)
            guard let name = fields["Package"], let version = fields["Version"], let filename = fields["Filename"] else {
                continue
            }
            let arch = fields["Architecture"] ?? "iphoneos-arm64"
            let depends = (fields["Depends"] ?? "")
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            let size = Int64(fields["Size"] ?? "0") ?? 0
            let desc = fields["Description"] ?? ""

            results.append(DebPackageMetadata(
                name: name,
                version: version,
                architecture: arch,
                depends: depends,
                filename: filename,
                sizeBytes: size,
                sha256: fields["SHA256"],
                description: desc
            ))
        }
        return results
    }

    public static func parseDebianStanza(_ stanza: String) -> [String: String] {
        var fields: [String: String] = [:]
        var lastKey: String?
        for rawLine in stanza.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(rawLine)
            if line.hasPrefix(" ") || line.hasPrefix("\t") {
                if let key = lastKey {
                    fields[key, default: ""] += "\n" + line.trimmingCharacters(in: .whitespaces)
                }
                continue
            }
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = String(line[..<colon]).trimmingCharacters(in: .whitespaces)
            let val = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            fields[key] = val
            lastKey = key
        }
        return fields
    }

    public static func parseArArchive(_ data: Data) throws -> [ArArchiveMember] {
        let magic = Data("!<arch>\n".utf8)
        guard data.count >= magic.count, data.prefix(magic.count) == magic else {
            throw DebArchiveError.invalidArMagic
        }

        var members: [ArArchiveMember] = []
        var offset = magic.count
        let headerSize = 60

        while offset + headerSize <= data.count {
            let header = data[(data.startIndex + offset)..<(data.startIndex + offset + headerSize)]
            let nameRaw = String(decoding: header[header.startIndex..<(header.startIndex + 16)], as: UTF8.self)
                .trimmingCharacters(in: .whitespaces)
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let sizeRaw = String(decoding: header[(header.startIndex + 48)..<(header.startIndex + 58)], as: UTF8.self)
                .trimmingCharacters(in: .whitespaces)
            guard let memberSize = Int(sizeRaw), memberSize >= 0 else {
                throw DebArchiveError.truncatedMember
            }

            offset += headerSize
            guard offset + memberSize <= data.count else {
                throw DebArchiveError.truncatedMember
            }
            let body = Data(data[(data.startIndex + offset)..<(data.startIndex + offset + memberSize)])
            members.append(ArArchiveMember(name: nameRaw, size: memberSize, data: body))

            offset += memberSize
            if offset % 2 != 0 {
                offset += 1
            }
        }
        return members
    }

    private func loadInstalled() {
        guard let data = try? Data(contentsOf: paths.installedPackagesURL),
              let decoded = try? JSONDecoder().decode([InstalledDebPackage].self, from: data) else {
            return
        }
        installed = decoded
    }

    private func persistInstalled() {
        guard let data = try? JSONEncoder().encode(installed) else { return }
        try? data.write(to: paths.installedPackagesURL, options: [.atomic])
    }
}
