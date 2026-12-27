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
    @Published public private(set) var authorizationStatus: CLAuthorizationStatus

    private let locationManager = CLLocationManager()

    public override init() {
        self.authorizationStatus = locationManager.authorizationStatus
        super.init()
        locationManager.delegate = self
        locationManager.desiredAccuracy = kCLLocationAccuracyThreeKilometers
        locationManager.distanceFilter = CLLocationDistanceMax
        locationManager.pausesLocationUpdatesAutomatically = false
    }

    public func setEnabled(_ enabled: Bool) {
        guard enabled != isEnabled else { return }
        if enabled {
            if locationManager.authorizationStatus == .notDetermined {
                locationManager.requestAlwaysAuthorization()
            }
            locationManager.desiredAccuracy = kCLLocationAccuracyThreeKilometers
            locationManager.allowsBackgroundLocationUpdates = true
            locationManager.showsBackgroundLocationIndicator = true
            locationManager.startUpdatingLocation()
            isEnabled = true
        } else {
            locationManager.stopUpdatingLocation()
            locationManager.allowsBackgroundLocationUpdates = false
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
