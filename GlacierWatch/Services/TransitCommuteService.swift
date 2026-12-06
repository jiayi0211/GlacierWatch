import Foundation
import Combine
import CoreLocation

enum TransitMode: String, Codable, CaseIterable, Identifiable {
    case countdown = "地铁/倒计时"
    case geofence  = "站点围栏/测距"

    var id: String { rawValue }
}

struct SavedTransitStop: Identifiable, Codable, Equatable {
    let id: UUID
    var name: String
    var lineHint: String
    var defaultMinutes: Int
    var latitude: Double?
    var longitude: Double?
    var radiusMeters: Double

    init(
        id: UUID = UUID(),
        name: String,
        lineHint: String = "地铁/公交",
        defaultMinutes: Int = 25,
        latitude: Double? = nil,
        longitude: Double? = nil,
        radiusMeters: Double = 700
    ) {
        self.id = id
        self.name = name
        self.lineHint = lineHint
        self.defaultMinutes = defaultMinutes
        self.latitude = latitude
        self.longitude = longitude
        self.radiusMeters = radiusMeters
    }

    var hasCoordinate: Bool {
        latitude != nil && longitude != nil
    }

    static let defaultStops: [SavedTransitStop] = [
        SavedTransitStop(name: "回家站", lineHint: "常用通勤", defaultMinutes: 25),
        SavedTransitStop(name: "公司站", lineHint: "常用通勤", defaultMinutes: 30),
        SavedTransitStop(name: "换乘大站", lineHint: "地铁换乘", defaultMinutes: 15)
    ]
}

/// 坐车防过站实时行程状态（同时为后续接入系统 ActivityKit 灵动岛预留数据结构）
struct ActiveTransitRide: Codable, Equatable {
    let id: UUID
    var destinationName: String
    var lineHint: String
    var mode: TransitMode
    var startedAt: Date
    var targetArrivalAt: Date?
    var leadMinutes: Int
    var targetLatitude: Double?
    var targetLongitude: Double?
    var alertRadiusMeters: Double
    var initialDistanceMeters: Double?
    var currentDistanceMeters: Double?
    var hasTriggeredArrival: Bool
}

/// 坐车防过站提醒服务（App 内顶部灵动胶囊 + 地理围栏测距 + 地铁倒计时 + iOS 时效性通知经 ANCS 震动手表）
final class TransitCommuteService: NSObject, ObservableObject {
    @Published var activeRide: ActiveTransitRide? { didSet { persistActiveRide() } }
    @Published var savedStops: [SavedTransitStop] = SavedTransitStop.defaultStops { didSet { persistSavedStops() } }
    @Published var currentLocation: CLLocation?
    @Published var nowTick: Date = Date()

    var onArrivalTriggered: ((String, Int?) -> Void)?

    private let locationManager = CLLocationManager()
    private var timer: Timer?
    private weak var notificationService: LocalNotificationService?

    private enum Keys {
        static let activeRide = "glacierwatch.transit.activeRide.v1"
        static let savedStops = "glacierwatch.transit.savedStops.v1"
    }

    override init() {
        super.init()
        locationManager.delegate = self
        locationManager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        loadPersisted()
        if activeRide != nil {
            startTicker()
        }
    }

    func bindNotificationService(_ service: LocalNotificationService) {
        self.notificationService = service
    }

    func requestLocationForCurrentStop() {
        locationManager.requestWhenInUseAuthorization()
        locationManager.requestLocation()
    }

    func startCountdownRide(destination: String, lineHint: String, minutes: Int, leadMinutes: Int = 5) {
        let trimmed = destination.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = trimmed.isEmpty ? "目的地站点" : trimmed
        let clampedMin = max(1, min(240, minutes))
        let now = Date()
        let eta = now.addingTimeInterval(TimeInterval(clampedMin * 60))

        let ride = ActiveTransitRide(
            id: UUID(),
            destinationName: title,
            lineHint: lineHint.isEmpty ? "地铁/公交" : lineHint,
            mode: .countdown,
            startedAt: now,
            targetArrivalAt: eta,
            leadMinutes: min(leadMinutes, max(1, clampedMin - 1)),
            targetLatitude: nil,
            targetLongitude: nil,
            alertRadiusMeters: 700,
            initialDistanceMeters: nil,
            currentDistanceMeters: nil,
            hasTriggeredArrival: false
        )
        activeRide = ride
        notificationService?.scheduleTransitCountdownAlerts(
            destination: title,
            totalSeconds: TimeInterval(clampedMin * 60),
            leadMinutes: ride.leadMinutes
        )
        startTicker()
    }

    func startGeofenceRide(stop: SavedTransitStop, fallbackMinutes: Int? = nil) {
        guard let lat = stop.latitude, let lon = stop.longitude else {
            startCountdownRide(
                destination: stop.name,
                lineHint: stop.lineHint,
                minutes: fallbackMinutes ?? stop.defaultMinutes,
                leadMinutes: 5
            )
            return
        }

        locationManager.requestWhenInUseAuthorization()
        let targetLoc = CLLocation(latitude: lat, longitude: lon)
        let initialDist = currentLocation?.distance(from: targetLoc)

        let ride = ActiveTransitRide(
            id: UUID(),
            destinationName: stop.name,
            lineHint: stop.lineHint,
            mode: .geofence,
            startedAt: Date(),
            targetArrivalAt: fallbackMinutes.map { Date().addingTimeInterval(TimeInterval($0 * 60)) },
            leadMinutes: 5,
            targetLatitude: lat,
            targetLongitude: lon,
            alertRadiusMeters: max(200, stop.radiusMeters),
            initialDistanceMeters: initialDist,
            currentDistanceMeters: initialDist,
            hasTriggeredArrival: false
        )
        activeRide = ride

        if CLLocationManager.isMonitoringAvailable(for: CLCircularRegion.self) {
            stopAllGeofences()
            let region = CLCircularRegion(
                center: CLLocationCoordinate2D(latitude: lat, longitude: lon),
                radius: min(max(200, stop.radiusMeters), locationManager.maximumRegionMonitoringDistance),
                identifier: "glacierwatch.stop.\(stop.id.uuidString)"
            )
            region.notifyOnEntry = true
            region.notifyOnExit = false
            locationManager.startMonitoring(for: region)
        }
        locationManager.startUpdatingLocation()
        startTicker()
    }

    func stopActiveRide() {
        activeRide = nil
        notificationService?.cancelTransitAlerts()
        stopAllGeofences()
        locationManager.stopUpdatingLocation()
        timer?.invalidate()
        timer = nil
    }

    func addSavedStop(
        name: String,
        lineHint: String,
        defaultMinutes: Int,
        useCurrentLocation: Bool,
        radiusMeters: Double,
        explicitLatitude: Double? = nil,
        explicitLongitude: Double? = nil
    ) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let lat = explicitLatitude ?? (useCurrentLocation ? currentLocation?.coordinate.latitude : nil)
        let lon = explicitLongitude ?? (useCurrentLocation ? currentLocation?.coordinate.longitude : nil)
        let stop = SavedTransitStop(
            name: trimmed,
            lineHint: lineHint.isEmpty ? "常用站点" : lineHint,
            defaultMinutes: max(3, min(180, defaultMinutes)),
            latitude: lat,
            longitude: lon,
            radiusMeters: max(200, min(3000, radiusMeters))
        )
        savedStops.insert(stop, at: 0)
    }

    func bindCurrentLocation(to stopID: UUID) -> Bool {
        guard let coord = currentLocation?.coordinate,
              let idx = savedStops.firstIndex(where: { $0.id == stopID }) else {
            requestLocationForCurrentStop()
            return false
        }
        savedStops[idx].latitude = coord.latitude
        savedStops[idx].longitude = coord.longitude
        return true
    }

    func removeSavedStop(_ stop: SavedTransitStop) {
        savedStops.removeAll { $0.id == stop.id }
    }

    // MARK: - Live Progress Computation

    var remainingText: String {
        guard let ride = activeRide else { return "" }
        if ride.mode == .geofence, let dist = ride.currentDistanceMeters {
            if dist >= 1000 {
                return String(format: "距 %.1f km", dist / 1000.0)
            } else {
                return "距 \(Int(dist.rounded())) m"
            }
        }
        guard let eta = ride.targetArrivalAt else { return "行程中" }
        let rem = max(0, Int(eta.timeIntervalSince(nowTick)))
        if rem == 0 { return "即将到站" }
        let mins = rem / 60
        let secs = rem % 60
        return mins > 0 ? "剩 \(mins)分\(String(format: "%02d", secs))秒" : "剩 \(secs)秒"
    }

    var progressFraction: Double {
        guard let ride = activeRide else { return 0 }
        if ride.mode == .geofence,
           let initD = ride.initialDistanceMeters, initD > ride.alertRadiusMeters,
           let curD = ride.currentDistanceMeters {
            let covered = max(0, initD - curD)
            return min(1.0, max(0.05, covered / (initD - ride.alertRadiusMeters)))
        }
        guard let eta = ride.targetArrivalAt else { return 0.25 }
        let total = max(1.0, eta.timeIntervalSince(ride.startedAt))
        let elapsed = max(0.0, nowTick.timeIntervalSince(ride.startedAt))
        return min(1.0, max(0.03, elapsed / total))
    }

    private func startTicker() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.nowTick = Date()
            if var ride = self.activeRide,
               ride.mode == .countdown,
               let eta = ride.targetArrivalAt,
               !ride.hasTriggeredArrival,
               self.nowTick >= eta {
                ride.hasTriggeredArrival = true
                self.activeRide = ride
                self.onArrivalTriggered?(ride.destinationName, nil)
            }
        }
    }

    private func stopAllGeofences() {
        for region in locationManager.monitoredRegions where region.identifier.hasPrefix("glacierwatch.stop.") {
            locationManager.stopMonitoring(for: region)
        }
    }

    private func loadPersisted() {
        let ud = UserDefaults.standard
        if let data = ud.data(forKey: Keys.savedStops), let decoded = try? JSONDecoder().decode([SavedTransitStop].self, from: data), !decoded.isEmpty {
            savedStops = decoded
        }
        if let data = ud.data(forKey: Keys.activeRide), let decoded = try? JSONDecoder().decode(ActiveTransitRide.self, from: data) {
            if let eta = decoded.targetArrivalAt, eta < Date().addingTimeInterval(-600) {
                activeRide = nil
            } else {
                activeRide = decoded
            }
        }
    }

    private func persistActiveRide() {
        let ud = UserDefaults.standard
        if let ride = activeRide, let data = try? JSONEncoder().encode(ride) {
            ud.set(data, forKey: Keys.activeRide)
        } else {
            ud.removeObject(forKey: Keys.activeRide)
        }
    }

    private func persistSavedStops() {
        if let data = try? JSONEncoder().encode(savedStops) {
            UserDefaults.standard.set(data, forKey: Keys.savedStops)
        }
    }
}

extension TransitCommuteService: CLLocationManagerDelegate {
    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let loc = locations.last else { return }
        DispatchQueue.main.async {
            self.currentLocation = loc
            guard var ride = self.activeRide,
                  ride.mode == .geofence,
                  let lat = ride.targetLatitude,
                  let lon = ride.targetLongitude else { return }

            let dist = loc.distance(from: CLLocation(latitude: lat, longitude: lon))
            if ride.initialDistanceMeters == nil {
                ride.initialDistanceMeters = max(dist, ride.alertRadiusMeters + 100)
            }
            ride.currentDistanceMeters = dist
            if !ride.hasTriggeredArrival && dist <= ride.alertRadiusMeters {
                ride.hasTriggeredArrival = true
                self.notificationService?.fireImmediateTransitArrival(destination: ride.destinationName, distanceMeters: Int(dist.rounded()))
                self.onArrivalTriggered?(ride.destinationName, Int(dist.rounded()))
            }
            self.activeRide = ride
        }
    }

    func locationManager(_ manager: CLLocationManager, didEnterRegion region: CLRegion) {
        guard region.identifier.hasPrefix("glacierwatch.stop.") else { return }
        DispatchQueue.main.async {
            guard var ride = self.activeRide, !ride.hasTriggeredArrival else { return }
            ride.hasTriggeredArrival = true
            self.activeRide = ride
            self.notificationService?.fireImmediateTransitArrival(destination: ride.destinationName, distanceMeters: Int(ride.alertRadiusMeters))
            self.onArrivalTriggered?(ride.destinationName, Int(ride.alertRadiusMeters))
        }
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        // 静默忽略单次定位超时，保留倒计时兜底
    }
}
