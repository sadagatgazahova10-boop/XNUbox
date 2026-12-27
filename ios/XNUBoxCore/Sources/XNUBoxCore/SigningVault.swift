import CryptoKit
import Foundation
import Security

public struct ImportedCertificateInfo: Codable, Equatable, Sendable {
    public let commonName: String
    public let teamID: String?
    public let notBefore: Date?
    public let expirationDate: Date?
    public let importedAt: Date
    public let fingerprintSHA256: String

    public var isExpired: Bool {
        guard let expirationDate else { return false }
        return Date() > expirationDate
    }
}

public struct ProvisioningProfileInfo: Codable, Equatable, Sendable {
    public let name: String
    public let teamID: String?
    public let appID: String?
    public let expirationDate: Date?
    public let getTaskAllow: Bool
    public let appGroups: [String]
    public let entitlementsXML: Data?

    public var isExpired: Bool {
        guard let expirationDate else { return false }
        return Date() > expirationDate
    }
}

public struct SignCacheEntry: Codable, Equatable, Sendable {
    public let sha256: String
    public let certificateFingerprint: String
    public let signedAt: Date
    public let identifier: String
    public let mode: String
    public let targetPath: String
}

public enum SigningVaultError: LocalizedError, Equatable {
    case pkcs12ImportFailed(OSStatus)
    case wrongPassword
    case noIdentityInPKCS12
    case expiredCertificate(Date)
    case expiredProvisioningProfile(Date)
    case teamIDMismatch(cert: String, profile: String)
    case invalidProvisioningProfile(String)
    case keychainWriteFailed(OSStatus)

    public var errorDescription: String? {
        switch self {
        case let .pkcs12ImportFailed(status):
            return "SecPKCS12Import завершился ошибкой OSStatus \(status)."
        case .wrongPassword:
            return "Неверный пароль от .p12 файла (errSecAuthFailed)."
        case .noIdentityInPKCS12:
            return "В .p12 файле не найден SecIdentity (сертификат + приватный ключ)."
        case let .expiredCertificate(date):
            return "Сертификат истёк: \(DateFormatter.localizedString(from: date, dateStyle: .medium, timeStyle: .short))."
        case let .expiredProvisioningProfile(date):
            return "Provisioning profile истёк: \(DateFormatter.localizedString(from: date, dateStyle: .medium, timeStyle: .short))."
        case let .teamIDMismatch(cert, profile):
            return "Несовпадение Team ID (сертификат: \(cert), профиль: \(profile))."
        case let .invalidProvisioningProfile(detail):
            return "Ошибка .mobileprovision: \(detail)"
        case let .keychainWriteFailed(status):
            return "Ошибка записи сертификата в Keychain (OSStatus \(status))."
        }
    }
}

/// Хранилище сертификатов (`.p12` + `.mobileprovision`), реальный ASN.1/CMS валидатор
/// и локальный подписчик Mach-O с SHA-256 кэшем (при смене 7-дневного сертификата
/// переподписываются только локальные Mach-O/.dylib без повторного скачивания).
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
        if status == errSecAuthFailed {
            let err = SigningVaultError.wrongPassword
            lastError = err.localizedDescription
            XNUBoxLogger.shared.error(err.localizedDescription, category: "Signing")
            throw err
        }
        guard status == errSecSuccess else {
            let err = SigningVaultError.pkcs12ImportFailed(status)
            lastError = err.localizedDescription
            XNUBoxLogger.shared.error(err.localizedDescription, category: "Signing")
            throw err
        }

        guard let items = rawItems as? [[String: Any]],
              let first = items.first,
              let identityObj = first[kSecImportItemIdentity as String] else {
            let err = SigningVaultError.noIdentityInPKCS12
            lastError = err.localizedDescription
            XNUBoxLogger.shared.error(err.localizedDescription, category: "Signing")
            throw err
        }
        let identityCF = identityObj as CFTypeRef
        guard CFGetTypeID(identityCF) == SecIdentityGetTypeID() else {
            let err = SigningVaultError.noIdentityInPKCS12
            lastError = err.localizedDescription
            XNUBoxLogger.shared.error(err.localizedDescription, category: "Signing")
            throw err
        }

        let identity = unsafeDowncast(identityCF, to: SecIdentity.self)
        var cert: SecCertificate?
        SecIdentityCopyCertificate(identity, &cert)
        guard let cert else {
            let err = SigningVaultError.noIdentityInPKCS12
            lastError = err.localizedDescription
            XNUBoxLogger.shared.error(err.localizedDescription, category: "Signing")
            throw err
        }

        let certDER = SecCertificateCopyData(cert) as Data
        let parsed = try? ASN1DER.parseX509Certificate(certDER)
        if let exp = parsed?.notAfter, exp < Date() {
            let err = SigningVaultError.expiredCertificate(exp)
            lastError = err.localizedDescription
            XNUBoxLogger.shared.error(err.localizedDescription, category: "Signing")
            throw err
        }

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
            let err = SigningVaultError.keychainWriteFailed(addStatus)
            lastError = err.localizedDescription
            XNUBoxLogger.shared.error(err.localizedDescription, category: "Signing")
            throw err
        }

        let cn = parsed?.commonName ?? (SecCertificateCopySubjectSummary(cert) as String?) ?? "Imported Certificate"
        let fingerprint = computeSHA256(for: certDER)

        certificateInfo = ImportedCertificateInfo(
            commonName: cn,
            teamID: provisioningInfo?.teamID,
            notBefore: parsed?.notBefore,
            expirationDate: parsed?.notAfter,
            importedAt: Date(),
            fingerprintSHA256: fingerprint
        )
        lastError = nil
        XNUBoxLogger.shared.info("Imported p12 certificate: \(cn)", category: "Signing")
    }

    public func importProvisioningProfile(from url: URL) throws {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }

        let raw = try Data(contentsOf: url)
        let plistData: Data
        do {
            plistData = try ASN1DER.extractProvisioningPlistFromCMS(raw)
        } catch {
            let err = SigningVaultError.invalidProvisioningProfile(error.localizedDescription)
            lastError = err.localizedDescription
            throw err
        }

        guard let plist = try PropertyListSerialization.propertyList(from: plistData, options: [], format: nil) as? [String: Any] else {
            let err = SigningVaultError.invalidProvisioningProfile("внутренний XML plist не читается.")
            lastError = err.localizedDescription
            throw err
        }

        let name = (plist["Name"] as? String) ?? url.lastPathComponent
        let teamID = (plist["TeamIdentifier"] as? [String])?.first
        let expiration = plist["ExpirationDate"] as? Date
        if let expiration, expiration < Date() {
            let err = SigningVaultError.expiredProvisioningProfile(expiration)
            lastError = err.localizedDescription
            throw err
        }

        let entitlements = plist["Entitlements"] as? [String: Any]
        let appID = entitlements?["application-identifier"] as? String
        let getTaskAllow = (entitlements?["get-task-allow"] as? Bool) ?? false
        let appGroups = (entitlements?["com.apple.security.application-groups"] as? [String]) ?? []

        let entXML = entitlements.flatMap {
            try? PropertyListSerialization.data(fromPropertyList: $0, format: .xml, options: 0)
        }

        provisioningInfo = ProvisioningProfileInfo(
            name: name,
            teamID: teamID,
            appID: appID,
            expirationDate: expiration,
            getTaskAllow: getTaskAllow,
            appGroups: appGroups,
            entitlementsXML: entXML
        )
        lastError = nil
    }

    public func loadKeychainIdentity() -> (certificateDER: Data, privateKey: SecKey)? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassIdentity,
            kSecAttrLabel as String: keychainLabel,
            kSecReturnRef as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess,
              let result,
              CFGetTypeID(result) == SecIdentityGetTypeID() else {
            return nil
        }

        let identity = unsafeDowncast(result, to: SecIdentity.self)
        var cert: SecCertificate?
        var key: SecKey?
        SecIdentityCopyCertificate(identity, &cert)
        SecIdentityCopyPrivateKey(identity, &key)
        guard let cert, let key else { return nil }
        return (SecCertificateCopyData(cert) as Data, key)
    }

    public func computeSHA256(for data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Переподписывает реальный Mach-O с кэшированием по паре `(sha256(input), certificateFingerprint)`.
    /// Если 7-дневный сертификат обновился, кэш промахивается и переподписывается ТОЛЬКО локальный бинарник.
    public func signAndCache(
        binaryData: Data,
        identifier: String,
        targetPath: String
    ) throws -> (entry: SignCacheEntry, cacheHit: Bool, signedBinary: Data) {
        try paths.ensureDirectories()
        let inputHash = computeSHA256(for: binaryData)
        let certFP = certificateInfo?.fingerprintSHA256 ?? "adhoc"

        if let existing = cachedEntries[targetPath],
           existing.sha256 == inputHash,
           existing.certificateFingerprint == certFP,
           let cachedData = try? Data(contentsOf: URL(fileURLWithPath: targetPath)) {
            return (existing, true, cachedData)
        }

        let identity = loadKeychainIdentity()
        let signedBinary: Data
        let mode: String
        if let identity {
            signedBinary = try MachOCodeSigner.signMachO(
                binaryData,
                identifier: identifier,
                teamID: provisioningInfo?.teamID,
                entitlementsXML: provisioningInfo?.entitlementsXML,
                certificateDER: identity.certificateDER,
                privateKey: identity.privateKey
            )
            mode = "cms-p12 (CodeDirectory + Entitlements + SignedData)"
        } else if let patched = try? MachOCodeSigner.signMachO(
            binaryData,
            identifier: identifier,
            entitlementsXML: provisioningInfo?.entitlementsXML
        ) {
            signedBinary = patched
            mode = "adhoc (CodeDirectory SHA-256)"
        } else {
            signedBinary = binaryData
            mode = "archive-sha256 (non-Mach-O)"
        }

        let entry = SignCacheEntry(
            sha256: inputHash,
            certificateFingerprint: certFP,
            signedAt: Date(),
            identifier: identifier,
            mode: mode,
            targetPath: targetPath
        )
        cachedEntries[targetPath] = entry
        persistManifest()
        return (entry, false, signedBinary)
    }

    /// Переподписывает все уже установленные локальные Mach-O/.dylib без повторного скачивания.
    public func resignAllCachedBinaries() -> (resigned: Int, failed: Int) {
        var resigned = 0
        var failed = 0
        let entries = Array(cachedEntries.values)
        for entry in entries {
            let url = URL(fileURLWithPath: entry.targetPath)
            guard let raw = try? Data(contentsOf: url) else { continue }
            do {
                let (_, hit, signed) = try signAndCache(
                    binaryData: raw,
                    identifier: entry.identifier,
                    targetPath: entry.targetPath
                )
                if !hit {
                    try signed.write(to: url, options: [.atomic])
                    resigned += 1
                }
            } catch {
                failed += 1
                lastError = error.localizedDescription
            }
        }
        return (resigned, failed)
    }

    public func clearCache() {
        cachedEntries.removeAll()
        persistManifest()
        try? FileManager.default.removeItem(at: paths.cacheSigned)
        try? paths.ensureDirectories()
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
