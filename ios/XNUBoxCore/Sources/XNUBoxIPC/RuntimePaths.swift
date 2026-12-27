import Foundation

/// Единая раскладка каталогов XNUBox в контейнере приложения (Documents / Caches / App Group).
public struct RuntimePaths: Sendable {
    public let root: URL
    public let rootfs: URL
    public let bin: URL
    public let lib: URL
    public let home: URL
    public let tmp: URL
    public let logs: URL
    public let cacheDeb: URL
    public let cacheSigned: URL
    public let cacheJDK: URL
    public let certs: URL
    public let pairing: URL
    public let state: URL

    public init(baseURL: URL? = nil) {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let base = baseURL ?? documents.appendingPathComponent("XNUBox", isDirectory: true)
        self.root = base
        self.rootfs = base.appendingPathComponent("rootfs", isDirectory: true)
        self.bin = base.appendingPathComponent("rootfs/usr/local/bin", isDirectory: true)
        self.lib = base.appendingPathComponent("rootfs/usr/local/lib", isDirectory: true)
        self.home = base.appendingPathComponent("rootfs/home/mobile", isDirectory: true)
        self.tmp = base.appendingPathComponent("tmp", isDirectory: true)
        self.logs = base.appendingPathComponent("logs", isDirectory: true)
        self.cacheDeb = base.appendingPathComponent("cache/deb", isDirectory: true)
        self.cacheSigned = base.appendingPathComponent("cache/signed", isDirectory: true)
        self.cacheJDK = base.appendingPathComponent("cache/jdk", isDirectory: true)
        self.certs = base.appendingPathComponent("certs", isDirectory: true)
        self.pairing = base.appendingPathComponent("pairing", isDirectory: true)
        self.state = base.appendingPathComponent("state", isDirectory: true)
    }

    public static var defaultLogFileURL: URL {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return documents.appendingPathComponent("xnubox.log")
    }

    public var logFileURL: URL {
        Self.defaultLogFileURL
    }

    public func ensureDirectories() throws {
        let fm = FileManager.default
        let all = [root, rootfs, bin, lib, home, tmp, logs, cacheDeb, cacheSigned, cacheJDK, certs, pairing, state]
        for url in all {
            if !fm.fileExists(atPath: url.path) {
                try fm.createDirectory(at: url, withIntermediateDirectories: true)
            }
        }
    }

    public var signCacheManifestURL: URL {
        cacheSigned.appendingPathComponent("manifest.json")
    }

    public var installedPackagesURL: URL {
        state.appendingPathComponent("installed-packages.json")
    }

    public var defaultPairingFileURL: URL {
        pairing.appendingPathComponent("device.mobiledevicepairing")
    }
}
