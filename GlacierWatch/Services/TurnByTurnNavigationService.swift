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

/// 锁屏实景转向导航引擎（基于苹果免费 MapKit MKDirections — 国内走高德底层路线数据）
/// 原理：开启导航后启用后台高精度 GPS，手机锁屏放兜里时持续追踪折线进度，
/// 临近路口自动向 Redmi Watch 2 发送「⬅️ 左转 / ➡️ 右转 / ⬆️ 直行 / ↩️ 掉头」时效性 ANCS 强震提示，
/// 到达或手动停止后立即关闭后台定位，日常零耗电。
final class TurnByTurnNavigationService: NSObject, ObservableObject {
    @Published var previewDestination: TransitSearchPlace?
    @Published var previewSteps: [NavigationStepItem] = []
    @Published var previewTotalDistance: Double = 0
    @Published var previewExpectedTime: TimeInterval = 0
    @Published var isCalculatingRoute: Bool = false
    @Published var routeError: String?

    @Published var activeNav: ActiveTurnNavigation?

    var onNavEvent: ((String) -> Void)?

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
                self.previewTotalDistance = route.distance
                self.previewExpectedTime = route.expectedTravelTime
            }
        }
    }

    // MARK: - 2. 启动 / 停止锁屏导航

    func startNavigation(to place: TransitSearchPlace, mode: NavTransportMode) {
        if previewDestination?.name == place.name && !previewSteps.isEmpty {
            beginActiveSession(destinationName: place.name, destPoint: NavGeoPoint(lat: place.latitude, lon: place.longitude), mode: mode, steps: previewSteps, totalDistance: previewTotalDistance, expectedTime: previewExpectedTime)
            return
        }

        // 若尚未算路，先算路再直接启动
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
                self.previewTotalDistance = route.distance
                self.previewExpectedTime = route.expectedTravelTime
                self.beginActiveSession(destinationName: place.name, destPoint: NavGeoPoint(lat: place.latitude, lon: place.longitude), mode: mode, steps: built, totalDistance: route.distance, expectedTime: route.expectedTravelTime)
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

        // 开启锁屏后台 GPS 追踪（仅在导航进行中开启）
        locationManager.activityType = (mode == .driving) ? .automotiveNavigation : .fitness
        locationManager.requestAlwaysAuthorization()
        locationManager.allowsBackgroundLocationUpdates = true
        locationManager.pausesLocationUpdatesAutomatically = false
        locationManager.showsBackgroundLocationIndicator = true
        locationManager.startUpdatingLocation()

        notificationService?.fireTurnByTurnWatchAlert(
            arrow: dir.arrowEmoji,
            headline: "导航开始 · \(headline)",
            detail: "前往「\(destinationName)」· \(detail)"
        )
        onNavEvent?("已开启锁屏转向导航 -> \(destinationName)（共 \(steps.count) 步，锁屏后将自动推表提示左转/右转/直行）")
    }

    func stopNavigation() {
        activeNav = nil
        locationManager.stopUpdatingLocation()
        locationManager.allowsBackgroundLocationUpdates = false
        locationManager.showsBackgroundLocationIndicator = false
        notificationService?.clearNavigationAlerts()
        onNavEvent?("已结束锁屏转向导航并关闭后台 GPS")
    }

    /// 在家沙发上即可测试手表锁屏转向推送效果（依次推送：直行 -> 80米右转 -> 立即右转 -> 50米左转 -> 到达）
    func sendDemoTurnToWatch() {
        let samples: [(TurnDirection, String, String)] = [
            (.straight, "直行 280米", "沿建国门外大街直行 · 下一步右转（锁屏测试）"),
            (.right, "80米后右转", "准备右转进入东三环中路 · 剩余 1.2km"),
            (.right, "前方立即右转！", "立即右转进入东三环中路"),
            (.left, "50米后左转", "准备左转进入光华路 · 剩余 420m"),
            (.uTurn, "前方 40米 掉头", "请注意对向来车安全掉头"),
            (.arrive, "已到达目的地", "导航结束，后台定位已自动关闭")
        ]
        let item = samples[demoStepCursor % samples.count]
        demoStepCursor += 1
        notificationService?.fireTurnByTurnWatchAlert(arrow: item.0.arrowEmoji, headline: item.1, detail: item.2)
        onNavEvent?("已向手表发送模拟转向：\(item.0.arrowEmoji) \(item.1)")
    }

    // MARK: - 3. 实时位置推进与偏航重算（锁屏后台运行）

    private func processLocationUpdate(_ loc: CLLocation) {
        lastLocation = loc
        guard var nav = activeNav, !nav.steps.isEmpty else { return }

        // 检查是否已抵达最终目的地
        let distToDest = loc.distance(from: nav.destinationPoint.location)
        if distToDest <= 25 {
            notificationService?.fireTurnByTurnWatchAlert(
                arrow: TurnDirection.arrive.arrowEmoji,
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

        // 如果已经走过当前转弯点（距离下一个步骤路径更近且距当前转弯点 < 30m），推进到下一步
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
                    notificationService?.fireTurnByTurnWatchAlert(arrow: TurnDirection.straight.arrowEmoji, headline: straightHeadline, detail: detail)
                }
            }
        }

        let stepNow = nav.steps[idx]
        let upcomingStep = (idx + 1 < nav.steps.count) ? nav.steps[idx + 1] : stepNow
        let maneuverDist = loc.distance(from: stepNow.maneuverPoint.location)
        let upcomingDir = upcomingStep.direction

        // 估算剩余总距离与时间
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

        // 阶段 1：提前预告（步行 85m / 驾车 150m）
        if maneuverDist <= nav.mode.preAlertMeters && maneuverDist > nav.mode.immediateAlertMeters && !preAlertedSteps.contains(idx) {
            preAlertedSteps.insert(idx)
            notificationService?.fireTurnByTurnWatchAlert(
                arrow: upcomingDir.arrowEmoji,
                headline: "\(Self.formatMeters(maneuverDist))后\(upcomingDir.actionWord)",
                detail: nav.currentDetail
            )
        }

        // 阶段 2：临近路口强震执行（步行 24m / 驾车 45m）
        if maneuverDist <= nav.mode.immediateAlertMeters && !immediateAlertedSteps.contains(idx) {
            immediateAlertedSteps.insert(idx)
            notificationService?.fireTurnByTurnWatchAlert(
                arrow: upcomingDir.arrowEmoji,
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
                self.notificationService?.fireTurnByTurnWatchAlert(
                    arrow: nextDir.arrowEmoji,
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
            return immediate ? "即将到达目的地" : "\(formatMeters(distanceMeters))后到达"
        }
        if immediate {
            return "前方立即\(direction.actionWord)"
        }
        return "\(formatMeters(distanceMeters))后\(direction.actionWord)"
    }

    static func formatDetail(instruction: String, remainingMeters: Double) -> String {
        "\(instruction) · 总剩余 \(formatMeters(remainingMeters))"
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
