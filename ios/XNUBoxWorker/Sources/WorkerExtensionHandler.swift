import Foundation

/// Изолированный воркер пула Tier 2 (`NSExtension` Subprocess Pool).
/// Краш или OOM внутри этого процесса не завершает хост-приложение XNUBox.
public final class WorkerExtensionHandler: NSObject, NSExtensionRequestHandling {
    public func beginRequest(with context: NSExtensionContext) {
        let inputItems = context.inputItems as? [NSExtensionItem] ?? []
        let firstItem = inputItems.first
        let command = (firstItem?.userInfo?["command"] as? String) ?? ""
        let args = (firstItem?.userInfo?["args"] as? [String]) ?? []

        // TODO: Подключить запуск OpenJDK Zero/HotSpot или пропатченного MH_DYLIB
        // через App Group контейнер и вернуть реальный stdout/stderr/exitCode.
        let reply = NSExtensionItem()
        reply.userInfo = [
            "stdout": "",
            "stderr": "XNUBoxWorker получил задачу: \(command) \(args.joined(separator: " ")) (исполнитель бинарников ещё не смонтирован).",
            "exitCode": Int32(127)
        ]
        context.completeRequest(returningItems: [reply], completionHandler: nil)
    }
}
