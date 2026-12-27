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
            .lineLimit(1)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(badgeBackground)
            .foregroundStyle(badgeForeground)
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.16), lineWidth: 0.5)
            )
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
    }

    private var badgeBackground: Color {
        if manager.isAudioLoopActive || manager.fallbackLocation.isEnabled {
            return Color.white
        }
        return Color(white: 0.05)
    }

    private var badgeForeground: Color {
        if manager.isAudioLoopActive || manager.fallbackLocation.isEnabled {
            return Color.black
        }
        return Color(white: 0.56)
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
                Toggle("Daemon Mode (Silent Audio)", isOn: Binding(
                    get: { manager.isDaemonModeEnabled },
                    set: { manager.setDaemonMode($0) }
                ))
                .tint(.white)

                Picker("Auto-Stop Timeout", selection: $manager.idleTimeout) {
                    Text(IdleTimeoutOption.minutes15.displayTitle).tag(IdleTimeoutOption.minutes15)
                    Text(IdleTimeoutOption.minutes30.displayTitle).tag(IdleTimeoutOption.minutes30)
                    Text(IdleTimeoutOption.minutes60.displayTitle).tag(IdleTimeoutOption.minutes60)
                    Text(IdleTimeoutOption.unlimited.displayTitle).tag(IdleTimeoutOption.unlimited)
                }

                Picker("Battery Floor", selection: $manager.minimumBatteryThreshold) {
                    Text("15%").tag(Float(0.15))
                    Text("20%").tag(Float(0.20))
                    Text("25%").tag(Float(0.25))
                }

                Picker("PCM Sample Rate", selection: $manager.sampleRate) {
                    ForEach(SilentAudioKeepAlive.SampleRate.allCases) { rate in
                        Text(rate.label).tag(rate)
                    }
                }

                Toggle("Pause on Headset Conflict", isOn: $manager.pauseOnHeadsetConflict)
                    .tint(.white)
            } header: {
                Text("Daemon Mode (.playback + .mixWithOthers)")
            } footer: {
                Text("Does not interrupt music playback. Unlimited background mode can consume ~20–40% battery overnight.")
            }

            Section {
                Toggle("Fallback GPS Keep-Alive", isOn: Binding(
                    get: { fallbackGPS.isEnabled },
                    set: { fallbackGPS.setEnabled($0) }
                ))
                .tint(.white)

                if let gpsErr = fallbackGPS.lastError {
                    Text("▲ WARN: \(gpsErr)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(Color(white: 0.56))
                }
            } header: {
                Text("Fallback (Off by Default)")
            } footer: {
                Text(FallbackLocationKeepAlive.honestWarningText)
            }
        }
        .scrollContentBackground(.hidden)
        .background(Color.black.ignoresSafeArea())
        .tint(.white)
        .navigationTitle("Background")
    }
}
