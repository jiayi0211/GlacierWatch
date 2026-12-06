import Foundation
import Combine
import MapKit
import CoreLocation

enum NavTransportMode: String, CaseIterable, Identifiable {
    case walking = "步行/骑行"
    case driving = "驾车/电瓶车"

    var id: String { rawValue }

    var mkType: MKDirectionsTransportType {
        switch self {
        case .walking: return .walking
        case .driving: return .automobile
        }
    }

    var preAlertMeters: Double {
        switch self {
        case .walking: return 85
        case .driving: return 150
        }
    }

    var immediateAlertMeters: Double {
        switch self {
        case .walking: return 24
        case .driving: return 45
        }
    }
}

enum TurnDirection: String, Equatable {
    case left
    case slightLeft
    case right
    case slightRight
    case straight
    case uTurn
    case arrive

    var arrowEmoji: String {
        switch self {
        case .left:        return "⬅️"
        case .slightLeft:  return "↖️"
        case .right:       return "➡️"
        case .slightRight: return "↗️"
        case .straight:    return "⬆️"
        case .uTurn:       return "↩️"
        case .arrive:      return "🏁"
        }
    }

    var sfSymbol: String {
        switch self {
        case .left:        return "arrow.turn.up.left"
        case .slightLeft:  return "arrow.up.left"
        case .right:       return "arrow.turn.up.right"
        case .slightRight: return "arrow.up.right"
        case .straight:    return "arrow.up"
        case .uTurn:       return "arrow.uturn.left"
        case .arrive:      return "flag.checkered"
        }
    }

    var actionWord: String {
        switch self {
        case .left:        return "左转"
        case .slightLeft:  return "左前方转"
        case .right:       return "右转"
        case .slightRight: return "右前方转"
        case .straight:    return "直行"
        case .uTurn:       return "掉头"
        case .arrive:      return "到达目的地"
        }
    }

    static func parse(from rawInstruction: String, isLastStep: Bool) -> TurnDirection {
        if isLastStep { return .arrive }
        let s = rawInstruction.lowercased()
        if s.contains("掉头") || s.contains("调头") || s.contains("u-turn") || s.contains("u turn") {
            return .uTurn
        }
        if s.contains("到达") || s.contains("目的地") || s.contains("arrive") || s.contains("destination") {
            return .arrive
        }
        if s.contains("左前方") || s.contains("稍向左") || s.contains("微左") || s.contains("slight left") || s.contains("bear left") {
            return .slightLeft
        }
        if s.contains("右前方") || s.contains("稍向右") || s.contains("微右") || s.contains("slight right") || s.contains("bear right") {
            return .slightRight
        }
        if s.contains("左转") || s.contains("向左") || s.contains("靠左") || s.contains("left") {
            return .left
        }
        if s.contains("右转") || s.contains("向右") || s.contains("靠右") || s.contains("right") {
            return .right
        }
        return .straight
    }
}

struct NavGeoPoint: Equatable {
    let lat: Double
    let lon: Double

    var location: CLLocation {
        CLLocation(latitude: lat, longitude: lon)
    }
}

struct NavigationStepItem: Identifiable, Equatable {
    let id: Int
    let instruction: String
    let direction: TurnDirection
    let distanceMeters: Double
    let maneuverPoint: NavGeoPoint
    let pathPoints: [NavGeoPoint]
}

struct ActiveTurnNavigation: Equatable {
    let destinationName: String
    let destinationPoint: NavGeoPoint
    let mode: NavTransportMode
    var steps: [NavigationStepItem]
    var currentStepIndex: Int
    var totalDistanceMeters: Double
    var remainingDistanceMeters: Double
    var remainingTimeSeconds: TimeInterval
    var distanceToNextManeuverMeters: Double
    var currentDirection: TurnDirection
    var currentHeadline: String
    var currentDetail: String
}

/// 骑行/步行纯手表静默转向导航引擎（基于 Apple MapKit `MKDirections` 国内高德数据 + `XiaomiBleProtocolV1` 直推手表卡片）
/// 默认开启 `watchOnlySilentOnPhone = true`：
/// - 所有路口转向提醒通过加密 BLE (`7,1` 清除旧卡 + `7,0` 新转向卡) 直接震动并点亮 Redmi Watch 2 屏幕；
/// - 手机端完全不弹本地通知横幅，无论手机锁屏揣兜里还是亮屏挂车把上，手表均能亮屏强震提示转向！
final class TurnByTurnNavigationService: NSObject, ObservableObject {
    private static let watchOnlyPrefKey = "glacierwatch.nav.watchOnlySilentOnPhone"

    @Published var watchOnlySilentOnPhone: Bool = true {
        didSet {
            UserDefaults.standard.set(watchOnlySilentOnPhone, forKey: Self.watchOnlyPrefKey)
        }
    }

    @Published var previewDestination: TransitSearchPlace?
    @Published var previewSteps: [NavigationStepItem] = []
    @Published var previewRoutePoints: [NavGeoPoint] = []
    @Published var previewTotalDistance: Double = 0
    @Published var previewExpectedTime: TimeInterval = 0
    @Published var isCalculatingRoute: Bool = false
    @Published var routeError: String?
    @Published var currentLocation: CLLocation?

    @Published var activeNav: ActiveTurnNavigation?

    var onNavEvent: ((String) -> Void)?
    var onPushTurnToWatchBLE: ((TurnDirection, String, String) -> Bool)?
    var onClearTurnOnWatchBLE: (() -> Void)?

    private let locationManager = CLLocationManager()
    private weak var notificationService: LocalNotificationService?
    private var lastLocation: CLLocation?

    // 防止同一步骤重复刷屏震动
    private var preAlertedSteps: Set<Int> = []
    private var immediateAlertedSteps: Set<Int> = []
    private var announcedStraightSteps: Set<Int> = []
    private var lastRerouteAt: Date = .distantPast
    private var demoStepCursor: Int = 0

    override init() {
        super.init()
        if UserDefaults.standard.object(forKey: Self.watchOnlyPrefKey) != nil {
            watchOnlySilentOnPhone = UserDefaults.standard.bool(forKey: Self.watchOnlyPrefKey)
        } else {
            watchOnlySilentOnPhone = true
        }
        locationManager.delegate = self
        locationManager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        locationManager.distanceFilter = 5
        locationManager.activityType = .fitness
    }

    func bindNotificationService(_ service: LocalNotificationService) {
        self.notificationService = service
    }

    func requestLocationPermission() {
        locationManager.requestAlwaysAuthorization()
        locationManager.requestLocation()
    }

    // MARK: - 统一转向推送出口（默认纯手表加密直推，零手机横幅打扰）

    @discardableResult
    private func emitWatchTurnPrompt(direction: TurnDirection, headline: String, detail: String) -> Bool {
        let pushedViaBLE = onPushTurnToWatchBLE?(direction, headline, detail) ?? false
        if !watchOnlySilentOnPhone {
            notificationService?.fireTurnByTurnWatchAlert(
                arrow: direction.arrowEmoji,
                headline: headline,
                detail: detail
            )
        }
        return pushedViaBLE
    }

    // MARK: - 1. 算路预览（MKDirections，国内免 Key 走高德数据）

    func previewRoute(to place: TransitSearchPlace, mode: NavTransportMode) {
        previewDestination = place
        isCalculatingRoute = true
        routeError = nil
        previewSteps = []

        let req = MKDirections.Request()
        req.source = MKMapItem.forCurrentLocation()
        let destCoord = CLLocationCoordinate2D(latitude: place.latitude, longitude: place.longitude)
        req.destination = MKMapItem(placemark: MKPlacemark(coordinate: destCoord))
        req.transportType = mode.mkType
        req.requestsAlternateRoutes = false

        let directions = MKDirections(request: req)
        directions.calculate { [weak self] response, error in
            DispatchQueue.main.async {
                guard let self else { return }
                self.isCalculatingRoute = false
                if let error {
                    self.routeError = "路线规划失败：\(error.localizedDescription)（请确认已允许定位权限）"
                    return
                }
                guard let route = response?.routes.first else {
                    self.routeError = "未找到可用路线，请更换交通方式或搜索更精确的地点"
                    return
                }
                let built = Self.buildStepItems(from: route, destinationName: place.name)
                self.previewSteps = built
                self.previewRoutePoints = Self.extractPoints(from: route.polyline)
                self.previewTotalDistance = route.distance
                self.previewExpectedTime = route.expectedTravelTime
            }
        }
    }

    // MARK: - 2. 启动 / 停止骑行转向导航

    func startNavigation(to place: TransitSearchPlace, mode: NavTransportMode) {
        if previewDestination?.name == place.name && !previewSteps.isEmpty {
            beginActiveSession(
                destinationName: place.name,
                destPoint: NavGeoPoint(lat: place.latitude, lon: place.longitude),
                mode: mode,
                steps: previewSteps,
                totalDistance: previewTotalDistance,
                expectedTime: previewExpectedTime
            )
            return
        }

        isCalculatingRoute = true
        routeError = nil
        let req = MKDirections.Request()
        req.source = MKMapItem.forCurrentLocation()
        req.destination = MKMapItem(placemark: MKPlacemark(coordinate: CLLocationCoordinate2D(latitude: place.latitude, longitude: place.longitude)))
        req.transportType = mode.mkType

        MKDirections(request: req).calculate { [weak self] response, error in
            DispatchQueue.main.async {
                guard let self else { return }
                self.isCalculatingRoute = false
                guard error == nil, let route = response?.routes.first else {
                    self.routeError = "路线规划失败：\(error?.localizedDescription ?? "未知错误")"
                    return
                }
                let built = Self.buildStepItems(from: route, destinationName: place.name)
                self.previewDestination = place
                self.previewSteps = built
                self.previewRoutePoints = Self.extractPoints(from: route.polyline)
                self.previewTotalDistance = route.distance
                self.previewExpectedTime = route.expectedTravelTime
                self.beginActiveSession(
                    destinationName: place.name,
                    destPoint: NavGeoPoint(lat: place.latitude, lon: place.longitude),
                    mode: mode,
                    steps: built,
                    totalDistance: route.distance,
                    expectedTime: route.expectedTravelTime
                )
            }
        }
    }

    private func beginActiveSession(
        destinationName: String,
        destPoint: NavGeoPoint,
        mode: NavTransportMode,
        steps: [NavigationStepItem],
        totalDistance: Double,
        expectedTime: TimeInterval
    ) {
        preAlertedSteps.removeAll()
        immediateAlertedSteps.removeAll()
        announcedStraightSteps.removeAll()

        let firstStep = steps.first
        let nextTurnStep = steps.count > 1 ? steps[1] : firstStep
        let dir = nextTurnStep?.direction ?? .straight
        let dist0 = firstStep?.distanceMeters ?? totalDistance
        let headline = Self.formatHeadline(direction: dir, distanceMeters: dist0, immediate: false)
        let detail = Self.formatDetail(instruction: nextTurnStep?.instruction ?? "沿路线前行", remainingMeters: totalDistance)

        activeNav = ActiveTurnNavigation(
            destinationName: destinationName,
            destinationPoint: destPoint,
            mode: mode,
            steps: steps,
            currentStepIndex: 0,
            totalDistanceMeters: totalDistance,
            remainingDistanceMeters: totalDistance,
            remainingTimeSeconds: expectedTime,
            distanceToNextManeuverMeters: dist0,
            currentDirection: dir,
            currentHeadline: headline,
            currentDetail: detail
        )

        locationManager.activityType = (mode == .driving) ? .automotiveNavigation : .fitness
        locationManager.requestAlwaysAuthorization()
        locationManager.allowsBackgroundLocationUpdates = true
        locationManager.pausesLocationUpdatesAutomatically = false
        locationManager.showsBackgroundLocationIndicator = true
        locationManager.startUpdatingLocation()

        _ = emitWatchTurnPrompt(
            direction: dir,
            headline: "导航开始 · \(headline)",
            detail: "前往「\(destinationName)」· \(detail)"
        )
        let modeHint = watchOnlySilentOnPhone ? "纯手表静默直推（手机零弹窗）" : "手表 + 手机通知同步"
        onNavEvent?("已开启骑行转向导航 -> \(destinationName)（共 \(steps.count) 步 · \(modeHint)）")
    }

    func stopNavigation() {
        activeNav = nil
        locationManager.stopUpdatingLocation()
        locationManager.allowsBackgroundLocationUpdates = false
        locationManager.showsBackgroundLocationIndicator = false
        onClearTurnOnWatchBLE?()
        notificationService?.clearNavigationAlerts()
        onNavEvent?("已结束转向导航，已清除手表导航卡片并关闭后台 GPS")
    }

    private static let etaFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    /// 模拟转向测试：通过加密 BLE 直推手表亮屏强震显示（手机零弹窗打扰，极简高可读文案）
    @discardableResult
    func sendDemoTurnToWatch() -> Bool {
        let eta = Self.etaFormatter.string(from: Date().addingTimeInterval(480))
        let samples: [(TurnDirection, String, String)] = [
            (.left, "225米 左转", "进入 云桂桥 · \(eta)到达"),
            (.right, "200米 右转", "进入 幸福路 · 8分钟 2.3公里"),
            (.right, "前方立即右转", "右转进入 幸福路 · 剩余 1.8公里"),
            (.straight, "直行 350米", "沿建国门外大街 · 剩余 1.1公里"),
            (.uTurn, "40米 掉头", "注意安全掉头 · \(eta)到达"),
            (.arrive, "已到达目的地", "导航结束 · 祝出行愉快")
        ]
        let item = samples[demoStepCursor % samples.count]
        demoStepCursor += 1
        let pushedBLE = emitWatchTurnPrompt(direction: item.0, headline: item.1, detail: item.2)
        onNavEvent?("模拟转向直推手表：\(item.0.arrowEmoji) \(item.1) (BLE直推=\(pushedBLE), 手机零弹窗=\(watchOnlySilentOnPhone))")
        return pushedBLE
    }

    // MARK: - 3. 实时位置推进与偏航重算

    private func processLocationUpdate(_ loc: CLLocation) {
        lastLocation = loc
        currentLocation = loc
        guard var nav = activeNav, !nav.steps.isEmpty else { return }

        let distToDest = loc.distance(from: nav.destinationPoint.location)
        if distToDest <= 25 {
            _ = emitWatchTurnPrompt(
                direction: .arrive,
                headline: "已到达：\(nav.destinationName)",
                detail: "导航已完成，后台定位已自动关闭。"
            )
            onNavEvent?("已到达目的地「\(nav.destinationName)」，自动结束导航")
            stopNavigation()
            return
        }

        var idx = min(nav.currentStepIndex, nav.steps.count - 1)
        let currentStep = nav.steps[idx]
        let distToManeuver = loc.distance(from: currentStep.maneuverPoint.location)

        if idx + 1 < nav.steps.count {
            let nextStep = nav.steps[idx + 1]
            let distToNextPath = Self.minDistance(from: loc, to: nextStep.pathPoints)
            if distToManeuver <= 20 || (distToManeuver <= 45 && distToNextPath < 18 && distToNextPath < distToManeuver) {
                idx += 1
                nav.currentStepIndex = idx
                let entered = nav.steps[idx]
                let upcomingDir = (idx + 1 < nav.steps.count) ? nav.steps[idx + 1].direction : entered.direction
                if !announcedStraightSteps.contains(idx) && entered.distanceMeters >= 140 {
                    announcedStraightSteps.insert(idx)
                    let straightHeadline = "直行 \(Self.formatMeters(entered.distanceMeters))"
                    let detail = "下一步 \(upcomingDir.actionWord) · \(entered.instruction)"
                    _ = emitWatchTurnPrompt(direction: .straight, headline: straightHeadline, detail: detail)
                }
            }
        }

        let stepNow = nav.steps[idx]
        let upcomingStep = (idx + 1 < nav.steps.count) ? nav.steps[idx + 1] : stepNow
        let maneuverDist = loc.distance(from: stepNow.maneuverPoint.location)
        let upcomingDir = upcomingStep.direction

        let tailDist = nav.steps.dropFirst(idx + 1).reduce(0.0) { $0 + $1.distanceMeters }
        let remDist = maneuverDist + tailDist
        let speed = max(nav.mode == .driving ? 6.0 : 1.3, loc.speed > 0.5 ? loc.speed : (nav.mode == .driving ? 8.0 : 1.4))

        nav.remainingDistanceMeters = remDist
        nav.remainingTimeSeconds = remDist / speed
        nav.distanceToNextManeuverMeters = maneuverDist
        nav.currentDirection = upcomingDir
        nav.currentHeadline = Self.formatHeadline(direction: upcomingDir, distanceMeters: maneuverDist, immediate: maneuverDist <= nav.mode.immediateAlertMeters)
        nav.currentDetail = Self.formatDetail(instruction: upcomingStep.instruction, remainingMeters: remDist)
        activeNav = nav

        // 阶段 1：提前预告（步行/骑行 85m / 驾车 150m）
        if maneuverDist <= nav.mode.preAlertMeters && maneuverDist > nav.mode.immediateAlertMeters && !preAlertedSteps.contains(idx) {
            preAlertedSteps.insert(idx)
            _ = emitWatchTurnPrompt(
                direction: upcomingDir,
                headline: "\(Self.formatMeters(maneuverDist))后\(upcomingDir.actionWord)",
                detail: nav.currentDetail
            )
        }

        // 阶段 2：临近路口强震执行（步行/骑行 24m / 驾车 45m）
        if maneuverDist <= nav.mode.immediateAlertMeters && !immediateAlertedSteps.contains(idx) {
            immediateAlertedSteps.insert(idx)
            _ = emitWatchTurnPrompt(
                direction: upcomingDir,
                headline: "前方立即\(upcomingDir.actionWord)！",
                detail: upcomingStep.instruction
            )
        }

        // 偏航自动重算（离当前折线 > 65m 且距上次重算 >= 18s）
        let distToTrack = Self.minDistance(from: loc, to: stepNow.pathPoints)
        if distToTrack > 65 && Date().timeIntervalSince(lastRerouteAt) >= 18 {
            lastRerouteAt = Date()
            rerouteInBackground(from: loc, nav: nav)
        }
    }

    private func rerouteInBackground(from loc: CLLocation, nav: ActiveTurnNavigation) {
        let req = MKDirections.Request()
        req.source = MKMapItem(placemark: MKPlacemark(coordinate: loc.coordinate))
        req.destination = MKMapItem(placemark: MKPlacemark(coordinate: CLLocationCoordinate2D(latitude: nav.destinationPoint.lat, longitude: nav.destinationPoint.lon)))
        req.transportType = nav.mode.mkType

        MKDirections(request: req).calculate { [weak self] response, error in
            DispatchQueue.main.async {
                guard let self, var current = self.activeNav, error == nil, let route = response?.routes.first else { return }
                let rebuilt = Self.buildStepItems(from: route, destinationName: current.destinationName)
                guard !rebuilt.isEmpty else { return }
                self.preAlertedSteps.removeAll()
                self.immediateAlertedSteps.removeAll()
                self.announcedStraightSteps.removeAll()
                current.steps = rebuilt
                current.currentStepIndex = 0
                current.totalDistanceMeters = route.distance
                current.remainingDistanceMeters = route.distance
                current.remainingTimeSeconds = route.expectedTravelTime
                let nextDir = (rebuilt.count > 1 ? rebuilt[1].direction : rebuilt[0].direction)
                current.currentDirection = nextDir
                current.currentHeadline = "已重算 · \(Self.formatMeters(rebuilt[0].distanceMeters))后\(nextDir.actionWord)"
                self.activeNav = current
                _ = self.emitWatchTurnPrompt(
                    direction: nextDir,
                    headline: current.currentHeadline,
                    detail: rebuilt.count > 1 ? rebuilt[1].instruction : rebuilt[0].instruction
                )
            }
        }
    }

    // MARK: - Formatting & Geometry Helpers

    private static func buildStepItems(from route: MKRoute, destinationName: String) -> [NavigationStepItem] {
        let validSteps = route.steps.filter { !$0.instructions.isEmpty || $0.distance > 0 }
        let source = validSteps.isEmpty ? route.steps : validSteps
        var items: [NavigationStepItem] = []
        for (idx, step) in source.enumerated() {
            let isLast = (idx == source.count - 1)
            let text = step.instructions.isEmpty ? (isLast ? "到达 \(destinationName)" : "沿当前道路前行") : step.instructions
            let dir = TurnDirection.parse(from: text, isLastStep: isLast)
            let pts = extractPoints(from: step.polyline)
            let maneuver = pts.last ?? NavGeoPoint(lat: 0, lon: 0)
            items.append(NavigationStepItem(
                id: idx,
                instruction: text,
                direction: dir,
                distanceMeters: step.distance,
                maneuverPoint: maneuver,
                pathPoints: pts
            ))
        }
        return items
    }

    private static func extractPoints(from polyline: MKPolyline) -> [NavGeoPoint] {
        let count = polyline.pointCount
        guard count > 0 else { return [] }
        var coords = [CLLocationCoordinate2D](repeating: kCLLocationCoordinate2DInvalid, count: count)
        polyline.getCoordinates(&coords, range: NSRange(location: 0, length: count))
        return coords.map { NavGeoPoint(lat: $0.latitude, lon: $0.longitude) }
    }

    private static func minDistance(from loc: CLLocation, to points: [NavGeoPoint]) -> Double {
        guard !points.isEmpty else { return 0 }
        var best = Double.greatestFiniteMagnitude
        for pt in points {
            let d = loc.distance(from: pt.location)
            if d < best { best = d }
        }
        return best
    }

    static func formatMeters(_ m: Double) -> String {
        if m >= 1000 {
            return String(format: "%.1f公里", m / 1000.0)
        }
        let rounded = max(10, Int((m / 10.0).rounded()) * 10)
        return "\(rounded)米"
    }

    static func formatHeadline(direction: TurnDirection, distanceMeters: Double, immediate: Bool) -> String {
        if direction == .arrive {
            return immediate ? "即将到达目的地" : "\(formatMeters(distanceMeters)) 到达"
        }
        if immediate {
            return "前方立即\(direction.actionWord)"
        }
        return "\(formatMeters(distanceMeters)) \(direction.actionWord)"
    }

    static func formatDetail(instruction: String, remainingMeters: Double, etaSeconds: TimeInterval? = nil) -> String {
        if let etaSeconds, etaSeconds > 0 {
            let etaStr = etaFormatter.string(from: Date().addingTimeInterval(etaSeconds))
            return "\(instruction) · \(etaStr)到达 (\(formatMeters(remainingMeters)))"
        }
        return "\(instruction) · 剩余 \(formatMeters(remainingMeters))"
    }
}

extension TurnByTurnNavigationService: CLLocationManagerDelegate {
    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let loc = locations.last else { return }
        DispatchQueue.main.async {
            self.processLocationUpdate(loc)
        }
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        // 忽略偶发 GPS 抖动，继续等待下一次有效定位
    }
}
