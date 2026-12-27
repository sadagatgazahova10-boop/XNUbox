import CryptoKit
import Foundation
import Security

public struct ImportedCertificateInfo: Codable, Equatable, Sendable {
    public let commonName: String
    public let teamID: String?
    public let expirationDate: Date?
    public let importedAt: Date
}

public struct ProvisioningProfileInfo: Codable, Equatable, Sendable {
    public let name: String
    public let teamID: String?
    public let appID: String?
    public let expirationDate: Date?
    public let getTaskAllow: Bool
}

public struct SignCacheEntry: Codable, Equatable, Sendable {
    public let sha256: String
    public let signedAt: Date
    public let identifier: String
    public let mode: String
}

public enum SigningVaultError: LocalizedError {
    case pkcs12ImportFailed(OSStatus)
    case noIdentityInPKCS12
    case invalidProvisioningProfile
    case keychainWriteFailed(OSStatus)

    public var errorDescription: String? {
        switch self {
        case let .pkcs12ImportFailed(status):
            return "SecPKCS12Import завершился ошибкой OSStatus \(status)."
        case .noIdentityInPKCS12:
            return "В .p12 файле не найден SecIdentity."
        case .invalidProvisioningProfile:
            return "Не удалось извлечь XML plist из .mobileprovision."
        case let .keychainWriteFailed(status):
            return "Ошибка записи сертификата в Keychain (OSStatus \(status))."
        }
    }
}

/// Хранилище сертификатов (`.p12` + `.mobileprovision` в Keychain) и локальный хэш-кеш переподписи (SHA-256).
@MainActor
public final class SigningVault: ObservableObject {
    @Published public private(set) var certificateInfo: ImportedCertificateInfo?
    @Published public private(set) var provisioningInfo: ProvisioningProfileInfo?
    @Published public private(set) var cachedEntries: [String: SignCacheEntry] = [:]
    @Published public private(set) var lastError: String?

    private let paths: RuntimePaths
    private let keychainLabel = "io.xnubox.signing.identity"

    public init(paths: RuntimePaths? = nil) {
        self.paths = paths ?? RuntimePaths()
        loadManifest()
    }

    public var hasCertificate: Bool {
        certificateInfo != nil
    }

    public func importP12(from url: URL, password: String) throws {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }

        let data = try Data(contentsOf: url)
        let options: [String: Any] = [kSecImportExportPassphrase as String: password]
        var rawItems: CFArray?
        let status = SecPKCS12Import(data as CFData, options as CFDictionary, &rawItems)
        guard status == errSecSuccess else {
            lastError = SigningVaultError.pkcs12ImportFailed(status).localizedDescription
            throw SigningVaultError.pkcs12ImportFailed(status)
        }

        guard let items = rawItems as? [[String: Any]],
              let first = items.first,
              let identityRef = first[kSecImportItemIdentity as String],
              CFGetTypeID(identityRef as CFTypeRef) == SecIdentityGetTypeID() else {
            throw SigningVaultError.noIdentityInPKCS12
        }

        let identity = (identityRef as CFTypeRef) as! SecIdentity
        var cert: SecCertificate?
        SecIdentityCopyCertificate(identity, &cert)

        let summary = cert.flatMap { SecCertificateCopySubjectSummary($0) as String? } ?? "Imported Certificate"

        // Сохраняем в Keychain (удаляем предыдущую запись по label).
        let deleteQuery: [String: Any] = [
            kSecClass as String: kSecClassIdentity,
            kSecAttrLabel as String: keychainLabel
        ]
        SecItemDelete(deleteQuery as CFDictionary)

        let addQuery: [String: Any] = [
            kSecClass as String: kSecClassIdentity,
            kSecValueRef as String: identity,
            kSecAttrLabel as String: keychainLabel,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        guard addStatus == errSecSuccess || addStatus == errSecDuplicateItem else {
            throw SigningVaultError.keychainWriteFailed(addStatus)
        }

        certificateInfo = ImportedCertificateInfo(
            commonName: summary,
            teamID: provisioningInfo?.teamID,
            expirationDate: provisioningInfo?.expirationDate,
            importedAt: Date()
        )
        lastError = nil
    }

    public func importProvisioningProfile(from url: URL) throws {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }

        let raw = try Data(contentsOf: url)
        guard let plistData = Self.extractEmbeddedPlist(from: raw),
              let plist = try PropertyListSerialization.propertyList(from: plistData, options: [], format: nil) as? [String: Any] else {
            throw SigningVaultError.invalidProvisioningProfile
        }

        let name = (plist["Name"] as? String) ?? url.lastPathComponent
        let teamID = (plist["TeamIdentifier"] as? [String])?.first
        let expiration = plist["ExpirationDate"] as? Date
        let entitlements = plist["Entitlements"] as? [String: Any]
        let appID = entitlements?["application-identifier"] as? String
        let getTaskAllow = (entitlements?["get-task-allow"] as? Bool) ?? false

        provisioningInfo = ProvisioningProfileInfo(
            name: name,
            teamID: teamID,
            appID: appID,
            expirationDate: expiration,
            getTaskAllow: getTaskAllow
        )
        lastError = nil
    }

    public func computeSHA256(for data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Проверяет хэш-кеш и формирует детерминированную запись подписи CodeDirectory SHA-256.
    /// Для полноценной CMS-подписи под устройством без TrollStore требуется внешний signer с CMS-ключом
    /// из `.p12` (TODO: добавить CMS ASN.1 wrapper поверх `CodeDirectory` при наличии identity).
    public func signAndCache(
        binaryData: Data,
        identifier: String,
        targetPath: String
    ) throws -> (entry: SignCacheEntry, cacheHit: Bool, blob: Data) {
        try paths.ensureDirectories()
        let hash = computeSHA256(for: binaryData)

        if let existing = cachedEntries[targetPath], existing.sha256 == hash {
            return (existing, true, binaryData)
        }

        let mode = hasCertificate ? "p12-identity-ready (CodeDirectory SHA-256)" : "adhoc (CodeDirectory SHA-256)"
        let entry = SignCacheEntry(sha256: hash, signedAt: Date(), identifier: identifier, mode: mode)
        cachedEntries[targetPath] = entry
        persistManifest()

        let codeDirBlob = Self.buildAdHocCodeDirectoryBlob(identifier: identifier, payload: binaryData)
        let signedArtifactURL = paths.cacheSigned.appendingPathComponent("\(hash.prefix(16)).csblob")
        try? codeDirBlob.write(to: signedArtifactURL, options: [.atomic])

        return (entry, false, codeDirBlob)
    }

    public func clearCache() {
        cachedEntries.removeAll()
        persistManifest()
        try? FileManager.default.removeItem(at: paths.cacheSigned)
        try? paths.ensureDirectories()
    }

    /// Минимальный бинарный `CS_MAGIC_EMBEDDED_SIGNATURE` + `CS_MAGIC_CODEDIRECTORY` (v0x20400, SHA-256 страницы по 4 КиБ).
    public static func buildAdHocCodeDirectoryBlob(identifier: String, payload: Data) -> Data {
        let pageSize = 4096
        let nCodeSlots = max(1, (payload.count + pageSize - 1) / pageSize)
        var hashes = Data()
        for idx in 0..<nCodeSlots {
            let start = idx * pageSize
            let end = min(payload.count, start + pageSize)
            let digest = SHA256.hash(data: payload[start..<end])
            hashes.append(contentsOf: digest)
        }

        let identData = Data(identifier.utf8) + Data([0])
        let cdHeaderSize = 44
        let identOffset = cdHeaderSize
        let hashOffset = identOffset + identData.count
        let cdLength = hashOffset + hashes.count

        var cd = Data()
        func appendBE(_ v: UInt32) { cd.append(contentsOf: withUnsafeBytes(of: v.bigEndian) { Array($0) }) }
        appendBE(0xFADE_0C02)          // CSMAGIC_CODEDIRECTORY
        appendBE(UInt32(cdLength))     // length
        appendBE(0x0002_0400)          // version
        appendBE(0x0000_0002)          // CS_ADHOC
        appendBE(UInt32(hashOffset))   // hashOffset
        appendBE(UInt32(identOffset))  // identOffset
        appendBE(0)                    // nSpecialSlots
        appendBE(UInt32(nCodeSlots))   // nCodeSlots
        appendBE(UInt32(payload.count))// codeLimit
        cd.append(32)                  // hashSize (SHA-256)
        cd.append(2)                   // hashType (CS_HASHTYPE_SHA256)
        cd.append(0)                   // platform
        cd.append(12)                  // pageSize (2^12 = 4096)
        appendBE(0)                    // spare2
        cd.append(identData)
        cd.append(hashes)

        // SuperBlob header
        let sbHeaderSize = 12 + 8
        let totalLen = sbHeaderSize + cd.count
        var sb = Data()
        func appendSB(_ v: UInt32) { sb.append(contentsOf: withUnsafeBytes(of: v.bigEndian) { Array($0) }) }
        appendSB(0xFADE_0CC0)          // CSMAGIC_EMBEDDED_SIGNATURE
        appendSB(UInt32(totalLen))     // length
        appendSB(1)                    // count
        appendSB(0)                    // CSSLOT_CODEDIRECTORY
        appendSB(UInt32(sbHeaderSize)) // offset
        sb.append(cd)
        return sb
    }

    private static func extractEmbeddedPlist(from data: Data) -> Data? {
        let startMarker = Data("<?xml".utf8)
        let endMarker = Data("</plist>".utf8)
        guard let start = data.range(of: startMarker)?.lowerBound,
              let endRange = data.range(of: endMarker, in: start..<data.endIndex) else {
            return nil
        }
        return Data(data[start..<endRange.upperBound])
    }

    private func loadManifest() {
        guard let data = try? Data(contentsOf: paths.signCacheManifestURL),
              let decoded = try? JSONDecoder().decode([String: SignCacheEntry].self, from: data) else {
            return
        }
        cachedEntries = decoded
    }

    private func persistManifest() {
        guard let data = try? JSONEncoder().encode(cachedEntries) else { return }
        try? data.write(to: paths.signCacheManifestURL, options: [.atomic])
    }
}
