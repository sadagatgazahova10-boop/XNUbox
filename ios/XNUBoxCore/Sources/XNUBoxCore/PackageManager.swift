import CryptoKit
import Foundation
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
    public let binaryPath: String?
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
    case sha256Mismatch(expected: String, actual: String)
    case networkFailure(String)
    case missingPackage(String)

    public var errorDescription: String? {
        switch self {
        case .invalidArMagic:
            return "Некорректный .deb: ожидалась сигнатура Debian ar (!<arch>\\n)."
        case .truncatedMember:
            return "Обрезанный элемент внутри .deb архива."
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
    case downloading = "1/4 Загрузка .deb (background URLSession)"
    case unpacking = "2/4 Распаковка ar/data.tar"
    case patching = "3/4 MachOPatcher (MH_DYLIB + libxnushim)"
    case signing = "4/4 SigningVault (hash-cache)"
    case completed = "Готово"
    case failed = "Ошибка"
}

/// Пакетный менеджер `pkg` под базу Procursus ARM64.
/// Поддерживает парсинг Debian `Packages`, `ar`-контейнеров `.deb`, SHA-256 проверку
/// и цепочку: download -> unpack -> MachOPatcher -> SigningVault -> cache.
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
        return try await runInstallPipeline(
            name: packageNameOverride ?? url.deletingPathExtension().lastPathComponent,
            version: "local",
            architecture: "iphoneos-arm64",
            debData: data,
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
        // Ставим в фоновую очередь URLSessionConfiguration.background если доступен downloader.
        backgroundDownloads?.enqueueDownload(from: url, packageName: "pkg-\(meta.name)-\(meta.version).deb")
        let (data, response) = try await URLSession.shared.data(from: url)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw DebArchiveError.networkFailure("HTTP \(http.statusCode)")
        }

        return try await runInstallPipeline(
            name: meta.name,
            version: meta.version,
            architecture: meta.architecture,
            debData: data,
            expectedSHA256: meta.sha256
        )
    }

    private func runInstallPipeline(
        name: String,
        version: String,
        architecture: String,
        debData: Data,
        expectedSHA256: String?
    ) async throws -> InstalledDebPackage {
        try paths.ensureDirectories()

        if let expected = expectedSHA256?.lowercased(), !expected.isEmpty {
            let actual = signingVault.computeSHA256(for: debData)
            guard actual == expected else {
                currentStage = .failed
                throw DebArchiveError.sha256Mismatch(expected: expected, actual: actual)
            }
        }

        currentStage = .unpacking
        let members = try Self.parseArArchive(debData)
        let dataMember = members.first { $0.name.hasPrefix("data.tar") }
        let cachedDebURL = paths.cacheDeb.appendingPathComponent("\(name)_\(version).deb")
        try? debData.write(to: cachedDebURL, options: [.atomic])

        var patchSummary = "ar ok (\(members.count) эл.); data.tar: \(dataMember?.name ?? "не найден")"
        var finalBinaryPath: String?
        var signHash: String?

        // Если внутри data.tar передан сырой Mach-O (или для последующей распаковки gzip/xz/zstd):
        currentStage = .patching
        let candidateOut = paths.bin.appendingPathComponent(name)
        if let payload = dataMember?.data, let patched = try? MachOPatcher.patchForDLOpen(payload) {
            currentStage = .signing
            let signed = try signingVault.signAndCache(
                binaryData: patched.data,
                identifier: "io.xnubox.pkg.\(name)",
                targetPath: candidateOut.path
            )
            try patched.data.write(to: candidateOut, options: [.atomic])
            finalBinaryPath = candidateOut.path
            signHash = signed.entry.sha256
            patchSummary = "MH_DYLIB=\(patched.report.convertedExecuteToDylib), PAGEZERO=\(patched.report.patchedPageZero), cacheHit=\(signed.cacheHit)"
        } else {
            // TODO: Подключить декомпрессию tar.gz / tar.xz / tar.zst (libarchive / libz / liblzma / libzstd)
            // для автоматического извлечения Mach-O бинарей из реальных Procursus .deb пакетов.
            currentStage = .signing
            let signed = try signingVault.signAndCache(
                binaryData: debData,
                identifier: "io.xnubox.deb.\(name)",
                targetPath: cachedDebURL.path
            )
            signHash = signed.entry.sha256
            patchSummary += " · ожидает libarchive/decompressor для data.tar.*"
        }

        let record = InstalledDebPackage(
            name: name,
            version: version,
            architecture: architecture,
            installedAt: Date(),
            binaryPath: finalBinaryPath,
            signCacheSHA256: signHash,
            patchSummary: patchSummary
        )
        installed.removeAll { $0.name == name }
        installed.insert(record, at: 0)
        persistInstalled()

        currentStage = .completed
        statusMessage = "Установлен \(name) \(version)"
        return record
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
                return "Установленных пакетов нет. Индекс Procursus: \(index.count) записей. Используйте: pkg update | pkg search <q> | pkg install <name>"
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
        default:
            return "Команды pkg: update | list | search <query> | install <name>"
        }
    }

    // MARK: - Debian Packages & ar Archive Parsers

    public static func parseDebianPackagesIndex(_ content: String) -> [DebPackageMetadata] {
        let blocks = content.components(separatedBy: "\n\n")
        var results: [DebPackageMetadata] = []
        results.reserveCapacity(blocks.count)

        for block in blocks {
            var fields: [String: String] = [:]
            var lastKey: String?

            for rawLine in block.split(separator: "\n", omittingEmptySubsequences: false) {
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

    public static func parseArArchive(_ data: Data) throws -> [ArArchiveMember] {
        let magic = Data("!<arch>\n".utf8)
        guard data.count >= magic.count, data.prefix(magic.count) == magic else {
            throw DebArchiveError.invalidArMagic
        }

        var members: [ArArchiveMember] = []
        var offset = magic.count
        let headerSize = 60

        while offset + headerSize <= data.count {
            let header = data[offset..<(offset + headerSize)]
            let nameRaw = String(decoding: header[offset..<(offset + 16)], as: UTF8.self)
                .trimmingCharacters(in: .whitespaces)
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let sizeRaw = String(decoding: header[(offset + 48)..<(offset + 58)], as: UTF8.self)
                .trimmingCharacters(in: .whitespaces)
            guard let memberSize = Int(sizeRaw), memberSize >= 0 else {
                throw DebArchiveError.truncatedMember
            }

            offset += headerSize
            guard offset + memberSize <= data.count else {
                throw DebArchiveError.truncatedMember
            }
            let body = Data(data[offset..<(offset + memberSize)])
            members.append(ArArchiveMember(name: nameRaw, size: memberSize, data: body))

            offset += memberSize
            if offset % 2 != 0 {
                offset += 1 // ar выравнивание по 2 байта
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
