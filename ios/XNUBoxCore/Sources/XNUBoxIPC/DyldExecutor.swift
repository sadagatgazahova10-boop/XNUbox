import Darwin
import Foundation

/// Исполнитель пропатченных `MH_DYLIB` через `dlopen()` со спуфингом `environ`.
public enum DyldExecutor {
    private static let envLock = NSLock()

    public static func loadAndInvoke(
        dylibURL: URL,
        symbol: String = "main",
        envOverrides: [String: String] = [:]
    ) -> Result<Int32, Error> {
        envLock.lock()
        var previous: [String: String?] = [:]
        for (k, v) in envOverrides {
            if let existing = getenv(k) {
                previous[k] = String(cString: existing)
            } else {
                previous[k] = nil
            }
            setenv(k, v, 1)
        }
        defer {
            for (k, oldVal) in previous {
                if let oldVal {
                    setenv(k, oldVal, 1)
                } else {
                    unsetenv(k)
                }
            }
            envLock.unlock()
        }

        guard let handle = dlopen(dylibURL.path, RTLD_NOW | RTLD_LOCAL) else {
            let msg = dlerror().map { String(cString: $0) } ?? "unknown dlopen error"
            return .failure(NSError(domain: "io.xnubox.dyld", code: 1, userInfo: [NSLocalizedDescriptionKey: msg]))
        }
        defer { dlclose(handle) }

        guard let sym = dlsym(handle, symbol) else {
            return .failure(NSError(domain: "io.xnubox.dyld", code: 2, userInfo: [NSLocalizedDescriptionKey: "Символ «\(symbol)» не найден в \(dylibURL.lastPathComponent)"]))
        }

        typealias EntryFn = @convention(c) (Int32, UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?) -> Int32
        let entry = unsafeBitCast(sym, to: EntryFn.self)
        let rc = entry(0, nil)
        return .success(rc)
    }
}
