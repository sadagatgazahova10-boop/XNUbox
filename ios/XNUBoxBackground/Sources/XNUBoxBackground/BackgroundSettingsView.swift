import SwiftUI

/// Бейдж в шапке XNUBox (`DAEMON · 1 srv · 42m`).
public struct DaemonStatusBadgeView: View {
    @ObservedObject private var manager: BackgroundDaemonManager

    public init(manager: BackgroundDaemonManager? = nil) {
        self.manager = manager ?? .shared
    }

    public var body: some View {
        Text(manager.headerBadgeText)
            .font(.system(size: 11, weight: .semibold, design: .monospaced))
            .monospacedDigit()
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(badgeBackground)
            .foregroundStyle(badgeForeground)
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
    }

    private var badgeBackground: Color {
        if manager.isAudioLoopActive { return Color.green.opacity(0.18) }
        if manager.fallbackLocation.isEnabled { return Color.blue.opacity(0.20) }
        return Color.secondary.opacity(0.15)
    }

    private var badgeForeground: Color {
        if manager.isAudioLoopActive { return .green }
        if manager.fallbackLocation.isEnabled { return .blue }
        return .secondary
    }
}

/// Экран `Settings → Background` с явным тумблером Daemon Mode,
/// предупреждением про 20–40% батареи за ночь и выключенным по умолчанию Fallback GPS Keep-Alive.
public struct BackgroundSettingsView: View {
    @ObservedObject private var manager: BackgroundDaemonManager
    @ObservedObject private var fallbackGPS: FallbackLocationKeepAlive

    public init(manager: BackgroundDaemonManager? = nil) {
        let resolved = manager ?? .shared
        self.manager = resolved
        self.fallbackGPS = resolved.fallbackLocation
    }

    public var body: some View {
        Form {
            Section {
                Toggle("Daemon Mode (Тихое аудио)", isOn: Binding(
                    get: { manager.isDaemonModeEnabled },
                    set: { manager.setDaemonMode($0) }
                ))

                Picker("Таймер автостопа", selection: $manager.idleTimeout) {
                    Text(IdleTimeoutOption.minutes15.displayTitle).tag(IdleTimeoutOption.minutes15)
                    Text(IdleTimeoutOption.minutes30.displayTitle).tag(IdleTimeoutOption.minutes30)
                    Text(IdleTimeoutOption.minutes60.displayTitle).tag(IdleTimeoutOption.minutes60)
                    Text(IdleTimeoutOption.unlimited.displayTitle).tag(IdleTimeoutOption.unlimited)
                }

                Picker("Порог батареи для автостопа", selection: $manager.minimumBatteryThreshold) {
                    Text("15%").tag(Float(0.15))
                    Text("20%").tag(Float(0.20))
                    Text("25%").tag(Float(0.25))
                }

                Picker("PCM Sample Rate (0.0 mono)", selection: $manager.sampleRate) {
                    ForEach(SilentAudioKeepAlive.SampleRate.allCases) { rate in
                        Text(rate.label).tag(rate)
                    }
                }

                Toggle("Пауза при конфликте гарнитуры / слуховых аппаратов", isOn: $manager.pauseOnHeadsetConflict)
            } header: {
                Text("Daemon Mode (AVAudioSession .playback + .mixWithOthers)")
            } footer: {
                Text("Не ставит на паузу Spotify/Apple Music. При забытом бесконечном режиме расход батареи может составить ~20–40% за ночь.")
            }

            Section {
                Toggle("Fallback GPS Keep-Alive (iSH-стайл)", isOn: Binding(
                    get: { fallbackGPS.isEnabled },
                    set: { fallbackGPS.setEnabled($0) }
                ))
            } header: {
                Text("Резервный обход (выключен по умолчанию)")
            } footer: {
                Text(FallbackLocationKeepAlive.honestWarningText)
            }
        }
        .navigationTitle("Фоновая работа")
    }
}
