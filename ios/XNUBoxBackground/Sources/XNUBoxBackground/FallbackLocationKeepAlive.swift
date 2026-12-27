import CoreLocation
import Foundation

/// Уровень 4: Резервный обход (iSH-стайл) — Background Location Keep-Alive.
/// ВЫКЛЮЧЕН ПО УМОЛЧАНИЮ. Предназначен только для случаев конфликта тихого аудио
/// со слуховыми аппаратами или внешним аудиооборудованием пользователя.
@MainActor
public final class FallbackLocationKeepAlive: NSObject, ObservableObject {
    public static let honestWarningText =
        "При включении Fallback GPS Keep-Alive система iOS будет постоянно отображать синий индикатор использования геолокации и ускорит разряд батареи. Точность снижена до 3 км (kCLLocationAccuracyThreeKilometers), координаты никуда не передаются."

    @Published public private(set) var isEnabled: Bool = false
    @Published public private(set) var authorizationStatus: CLAuthorizationStatus = .notDetermined
    @Published public private(set) var lastError: String?

    private var locationManager: CLLocationManager?

    public override init() {
        super.init()
    }

    private func ensureLocationManager() -> CLLocationManager {
        if let existing = locationManager { return existing }
        let manager = CLLocationManager()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyThreeKilometers
        manager.distanceFilter = CLLocationDistanceMax
        manager.pausesLocationUpdatesAutomatically = false
        authorizationStatus = manager.authorizationStatus
        locationManager = manager
        return manager
    }

    public func setEnabled(_ enabled: Bool) {
        guard enabled != isEnabled else { return }
        lastError = nil
        if enabled {
            let modes = Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String] ?? []
            let supportsBgLocation = modes.contains("location")
            let manager = ensureLocationManager()
            if manager.authorizationStatus == .notDetermined {
                manager.requestAlwaysAuthorization()
            }
            manager.desiredAccuracy = kCLLocationAccuracyThreeKilometers
            if supportsBgLocation {
                manager.allowsBackgroundLocationUpdates = true
                manager.showsBackgroundLocationIndicator = true
            } else {
                lastError = "UIBackgroundModes не включает location — работа только в foreground."
            }
            manager.startUpdatingLocation()
            isEnabled = true
        } else {
            locationManager?.stopUpdatingLocation()
            if let manager = locationManager, manager.allowsBackgroundLocationUpdates {
                manager.allowsBackgroundLocationUpdates = false
            }
            isEnabled = false
        }
    }
}

extension FallbackLocationKeepAlive: CLLocationManagerDelegate {
    public nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        Task { @MainActor [weak self] in
            self?.authorizationStatus = status
        }
    }

    public nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        // Координаты намеренно игнорируются и никуда не сохраняются.
    }

    public nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        // Не падаем при временных ошибках CoreLocation.
    }
}
