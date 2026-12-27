# XNUBoxBackground (Native iOS Swift Package)

Нативная подсистема фоновой работы `BackgroundDaemonManager` для **XNUBox** на реальных системных API iOS (`AVFoundation`, `BackgroundTasks`, `AVKit`, `CoreLocation`, `URLSession`, `Darwin` `flock`/`fcntl`, `SQLite3`, `DispatchSourceMemoryPressure`, `SwiftUI`).

## Состав пакета

- `Sources/XNUBoxBackground/BackgroundDaemonManager.swift` — координатор всех уровней, `BackgroundLease`, автостоп (последний lease / таймер 15/30/60 мин / батарея < 15–20%), `interruptionNotification`, `routeChangeNotification`, CLI `daemon on/off/status`, бейдж `DAEMON · N srv · Xm`.
- `Sources/XNUBoxBackground/SilentAudioKeepAlive.swift` — `AVAudioSession` (`.playback` + обязательный `.mixWithOthers`), нулевой PCM-буфер (`0.0`, `8–16 kHz mono`, `AVAudioEngine`), чистая остановка с `.notifyOthersOnDeactivation`.
- `Sources/XNUBoxBackground/ContinuedTaskRunner.swift` — `#available(iOS 26, *)` обёртка `BGContinuedProcessingTaskRequest` с проверкой префикса `<Bundle.main.bundleIdentifier>.continued.*` и откатом на `beginBackgroundTask` + предложение PiP / Daemon Mode на iOS < 26.
- `Sources/XNUBoxBackground/PiPTerminalController.swift` — нативный `AVPictureInPictureController` + `AVSampleBufferDisplayLayer` с живым `stdout` и прогрессом.
- `Sources/XNUBoxBackground/FallbackLocationKeepAlive.swift` — резервный `iSH`-стайл GPS (`kCLLocationAccuracyThreeKilometers`), выключен по умолчанию.
- `Sources/XNUBoxBackground/BackgroundTransferAndMosh.swift` — `URLSessionConfiguration.background` для крупных `pkg`/CLI и хелпер `mosh` (UDP) поверх `ssh`.
- `Sources/XNUBoxBackground/KillProtectionGuard.swift` — защита от `0xdead10cc` (`flock`/`fcntl` `F_UNLCK` + `sqlite3_wal_checkpoint_v2`/закрытие БД в App Group) и Jetsam (`didReceiveMemoryWarningNotification` + `DispatchSource.makeMemoryPressureSource`), снапшот вкладок (`cwd`, `env`, `history`).
- `Sources/XNUBoxBackground/BackgroundSettingsView.swift` — SwiftUI-экран `Settings → Background` и `DaemonStatusBadgeView`.
- `Info.plist` — ключи `UIBackgroundModes`, `BGTaskSchedulerPermittedIdentifiers` и описания разрешений.

## Подключение в Xcode

1. В Xcode: **File → Add Package Dependencies… → Add Local…** и выберите каталог `ios/XNUBoxBackground`.
2. Перенесите ключи из `ios/XNUBoxBackground/Info.plist` в `Info.plist` вашего iOS-таргета.
3. При запуске приложения зарегистрируйте обработчики `ContinuedTaskRunner.registerHandler(...)` и подключите колбэки `KillProtectionGuard` (`onPurgeMetalGlyphAtlas`, `onOffloadOldScrollbackToDisk`, `onPauseNonCriticalWorkers`, `onCollectTabsForSnapshot`).
