import SwiftUI
import MapKit

/// 交互式高德/Apple 地图导航画布（支持真实路线蓝色折线、目的地大头针与自动缩放居中）
private struct GlacierNavMapView: UIViewRepresentable {
    let userCoordinate: CLLocationCoordinate2D?
    let routeCoordinates: [CLLocationCoordinate2D]
    let destinationCoordinate: CLLocationCoordinate2D?
    let destinationTitle: String?
    let isDarkStyle: Bool

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> MKMapView {
        let map = MKMapView()
        map.delegate = context.coordinator
        map.showsUserLocation = true
        map.showsCompass = true
        map.showsScale = false
        map.overrideUserInterfaceStyle = isDarkStyle ? .dark : .unspecified
        let config = MKStandardMapConfiguration(elevationStyle: .realistic, emphasisStyle: .muted)
        config.showsTraffic = false
        map.preferredConfiguration = config
        return map
    }

    func updateUIView(_ map: MKMapView, context: Context) {
        map.overrideUserInterfaceStyle = isDarkStyle ? .dark : .unspecified

        // 1. 更新目的地标注
        let destSig = "\(destinationCoordinate?.latitude ?? 0)_\(destinationCoordinate?.longitude ?? 0)_\(destinationTitle ?? "")"
        if context.coordinator.lastDestSig != destSig {
            context.coordinator.lastDestSig = destSig
            let nonUserAnnotations = map.annotations.filter { !($0 is MKUserLocation) }
            map.removeAnnotations(nonUserAnnotations)
            if let coord = destinationCoordinate {
                let pin = MKPointAnnotation()
                pin.coordinate = coord
                pin.title = destinationTitle ?? "目的地"
                map.addAnnotation(pin)
            }
        }

        // 2. 更新规划蓝色路线折线
        let routeSig = "\(routeCoordinates.count)_\(routeCoordinates.first?.latitude ?? 0)_\(routeCoordinates.last?.latitude ?? 0)"
        if context.coordinator.lastRouteSig != routeSig {
            context.coordinator.lastRouteSig = routeSig
            map.removeOverlays(map.overlays)
            if routeCoordinates.count >= 2 {
                let polyline = MKPolyline(coordinates: routeCoordinates, count: routeCoordinates.count)
                map.addOverlay(polyline)
                let rect = polyline.boundingMapRect
                let inset = UIEdgeInsets(top: 150, left: 48, bottom: 260, right: 48)
                map.setVisibleMapRect(rect, edgePadding: inset, animated: true)
            } else if let coord = destinationCoordinate {
                let region = MKCoordinateRegion(center: coord, latitudinalMeters: 900, longitudinalMeters: 900)
                map.setRegion(region, animated: true)
            } else if let user = userCoordinate, !context.coordinator.didCenterOnUser {
                context.coordinator.didCenterOnUser = true
                let region = MKCoordinateRegion(center: user, latitudinalMeters: 1200, longitudinalMeters: 1200)
                map.setRegion(region, animated: true)
            }
        } else if routeCoordinates.isEmpty, destinationCoordinate == nil, let user = userCoordinate, !context.coordinator.didCenterOnUser {
            context.coordinator.didCenterOnUser = true
            let region = MKCoordinateRegion(center: user, latitudinalMeters: 1200, longitudinalMeters: 1200)
            map.setRegion(region, animated: true)
        }
    }

    final class Coordinator: NSObject, MKMapViewDelegate {
        var lastRouteSig: String = ""
        var lastDestSig: String = ""
        var didCenterOnUser: Bool = false

        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            if let poly = overlay as? MKPolyline {
                let renderer = MKPolylineRenderer(polyline: poly)
                renderer.strokeColor = UIColor(red: 0.11, green: 0.50, blue: 1.0, alpha: 0.96)
                renderer.lineWidth = 7.0
                renderer.lineCap = .round
                renderer.lineJoin = .round
                return renderer
            }
            return MKOverlayRenderer(overlay: overlay)
        }
    }
}

/// 出行导航 · 实景地图与锁屏推表中心：
/// 1. 地图转向导航（全屏深色/冰川实景地图 + 蓝色规划路线 + 顶部高对比转向黑卡 + 加密直推手表）
/// 2. 坐车防过站（地铁隧道倒计时 + 公交 Apple 地图 GPS 围栏 + 常用站点）
struct TransitReminderSheet: View {
    enum SheetMode: String, CaseIterable, Identifiable {
        case turnNav = "实景地图导航"
        case transit = "坐车防过站"
        var id: String { rawValue }
    }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @EnvironmentObject private var app: AppState

    @StateObject private var stationSearch = TransitStationSearchService()
    @State private var sheetMode: SheetMode = .turnNav
    @State private var navMode: NavTransportMode = .walking
    @State private var searchRadiusMeters: Double = 700
    @State private var showSearchDrawer: Bool = true
    @State private var lastDemoPreview: (direction: TurnDirection, headline: String, detail: String)? = nil

    @State private var destinationName: String = ""
    @State private var lineHint: String = "地铁"
    @State private var minutes: Int = 20
    @State private var leadMinutes: Int = 5

    @State private var newStopName: String = ""
    @State private var newStopMinutes: Int = 25
    @State private var newStopRadius: Double = 700
    @State private var useCurrentGPS: Bool = true

    private let quickPresets: [Int] = [10, 15, 20, 30, 45]

    private static let etaFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    private var activeRouteCoords: [CLLocationCoordinate2D] {
        if let nav = app.navigation.activeNav {
            let pts = nav.steps.flatMap(\.pathPoints)
            if pts.count >= 2 {
                return pts.map { CLLocationCoordinate2D(latitude: $0.lat, longitude: $0.lon) }
            }
        }
        return app.navigation.previewRoutePoints.map { CLLocationCoordinate2D(latitude: $0.lat, longitude: $0.lon) }
    }

    private var activeDestCoord: CLLocationCoordinate2D? {
        if let nav = app.navigation.activeNav {
            return CLLocationCoordinate2D(latitude: nav.destinationPoint.lat, longitude: nav.destinationPoint.lon)
        }
        if let place = app.navigation.previewDestination {
            return CLLocationCoordinate2D(latitude: place.latitude, longitude: place.longitude)
        }
        return nil
    }

    private var activeDestTitle: String? {
        app.navigation.activeNav?.destinationName ?? app.navigation.previewDestination?.name
    }

    private var liveUserCoord: CLLocationCoordinate2D? {
        (app.navigation.currentLocation ?? app.transit.currentLocation)?.coordinate
    }

    var body: some View {
        NavigationStack {
            ZStack {
                if sheetMode == .turnNav {
                    mapNavigationCockpit
                } else {
                    transitGuardListView
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Picker("模式", selection: $sheetMode) {
                        ForEach(SheetMode.allCases) { m in
                            Text(m.rawValue).tag(m)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 220)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                        .fontWeight(.semibold)
                }
            }
            .onAppear {
                if app.transit.activeRide != nil && app.navigation.activeNav == nil {
                    sheetMode = .transit
                }
                app.transit.requestLocationForCurrentStop()
                app.navigation.requestLocationPermission()
                stationSearch.updateReferenceLocation(app.transit.currentLocation)
            }
            .onChange(of: app.transit.currentLocation) { newLoc in
                stationSearch.updateReferenceLocation(newLoc)
            }
        }
    }

    // MARK: - 1. Full-Bleed Map Navigation Cockpit (Apple Maps / 高德深色玻璃驾驶舱风格)

    private var mapNavigationCockpit: some View {
        ZStack {
            GlacierNavMapView(
                userCoordinate: liveUserCoord,
                routeCoordinates: activeRouteCoords,
                destinationCoordinate: activeDestCoord,
                destinationTitle: activeDestTitle,
                isDarkStyle: true
            )
            .ignoresSafeArea(edges: .bottom)

            VStack(spacing: 10) {
                // Top Floating Dark-Glass Turn HUD Card
                if let nav = app.navigation.activeNav {
                    liveTurnHUDBanner(
                        direction: nav.currentDirection,
                        headline: nav.currentHeadline,
                        detail: nav.currentDetail,
                        destination: nav.destinationName,
                        remainingMeters: nav.remainingDistanceMeters,
                        etaSeconds: nav.remainingTimeSeconds,
                        isLive: true
                    )
                } else if let dest = app.navigation.previewDestination, !app.navigation.previewSteps.isEmpty {
                    let firstTurn = app.navigation.previewSteps.count > 1 ? app.navigation.previewSteps[1] : app.navigation.previewSteps[0]
                    liveTurnHUDBanner(
                        direction: firstTurn.direction,
                        headline: TurnByTurnNavigationService.formatHeadline(
                            direction: firstTurn.direction,
                            distanceMeters: app.navigation.previewSteps[0].distanceMeters,
                            immediate: false
                        ),
                        detail: firstTurn.instruction,
                        destination: dest.name,
                        remainingMeters: app.navigation.previewTotalDistance,
                        etaSeconds: app.navigation.previewExpectedTime,
                        isLive: false
                    )
                } else if let demo = lastDemoPreview {
                    liveTurnHUDBanner(
                        direction: demo.direction,
                        headline: demo.headline,
                        detail: demo.detail,
                        destination: "手表实测演示",
                        remainingMeters: 2300,
                        etaSeconds: 480,
                        isLive: false
                    )
                }

                Spacer()

                // Floating Watch-Push Status Bar & Quick Demo Action
                HStack(spacing: 8) {
                    Button {
                        app.navigation.watchOnlySilentOnPhone.toggle()
                        app.haptic(.light)
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: app.navigation.watchOnlySilentOnPhone ? "applewatch.radiowaves.left.and.right" : "iphone.and.arrow.forward")
                                .font(.system(size: 11, weight: .bold))
                            Text(app.navigation.watchOnlySilentOnPhone ? "仅震手表 · 手机零弹窗" : "手表 + 手机同步")
                                .font(.system(size: 11.5, weight: .semibold))
                        }
                        .foregroundColor(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(
                            Capsule()
                                .fill(Color(red: 0.06, green: 0.09, blue: 0.14).opacity(0.92))
                                .overlay(Capsule().stroke(app.navigation.watchOnlySilentOnPhone ? GlacierTheme.mint.opacity(0.6) : Color.white.opacity(0.18), lineWidth: 1))
                        )
                    }
                    .buttonStyle(.plain)

                    Spacer()

                    Button {
                        let samples: [(TurnDirection, String, String)] = [
                            (.left, "225米 左转", "进入 云桂桥 · 预计8分钟"),
                            (.right, "200米 右转", "进入 幸福路 · 2.3公里")
                        ]
                        lastDemoPreview = samples[Int(Date().timeIntervalSince1970) % samples.count]
                        app.sendDemoTurnPromptToWatch()
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "waveform.path")
                                .font(.system(size: 11, weight: .bold))
                            Text("模拟推表")
                                .font(.system(size: 11.5, weight: .bold))
                        }
                        .foregroundColor(.black)
                        .padding(.horizontal, 13)
                        .padding(.vertical, 8)
                        .background(Capsule().fill(GlacierTheme.mint))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 14)

                // Bottom Frosted Dark Control Deck
                bottomNavigationDeck
                    .padding(.horizontal, 12)
                    .padding(.bottom, 10)
            }
            .padding(.top, 10)
        }
    }

    private func liveTurnHUDBanner(
        direction: TurnDirection,
        headline: String,
        detail: String,
        destination: String,
        remainingMeters: Double,
        etaSeconds: TimeInterval,
        isLive: Bool
    ) -> some View {
        let etaMin = max(1, Int((etaSeconds / 60.0).rounded()))
        let arrivalStr = Self.etaFormatter.string(from: Date().addingTimeInterval(max(60, etaSeconds)))

        return VStack(spacing: 10) {
            HStack(spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [Color(red: 0.11, green: 0.50, blue: 1.0), Color(red: 0.06, green: 0.35, blue: 0.85)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .frame(width: 56, height: 56)
                    Image(systemName: direction.sfSymbol)
                        .font(.system(size: 28, weight: .heavy))
                        .foregroundColor(.white)
                }

                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(headline)
                            .font(.system(size: 22, weight: .bold, design: .rounded))
                            .monospacedDigit()
                            .foregroundColor(.white)
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                        Spacer(minLength: 4)
                        if isLive {
                            Text("导航中")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundColor(.black)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(Capsule().fill(GlacierTheme.mint))
                        }
                    }

                    Text(detail)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundColor(.white.opacity(0.82))
                        .lineLimit(2)
                }
            }

            HStack(spacing: 10) {
                Label(destination, systemImage: "mappin.and.ellipse")
                    .lineLimit(1)
                Spacer()
                Text("\(arrivalStr) 到达")
                    .foregroundColor(GlacierTheme.opticalCyan)
                Text("·")
                Text("\(etaMin) 分钟")
                Text("·")
                Text(TurnByTurnNavigationService.formatMeters(remainingMeters))
            }
            .font(.system(size: 11.5, weight: .semibold, design: .rounded))
            .monospacedDigit()
            .foregroundColor(.white.opacity(0.88))
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(Color.white.opacity(0.08)))
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .fill(Color(red: 0.055, green: 0.075, blue: 0.115).opacity(0.95))
                .overlay(
                    RoundedRectangle(cornerRadius: 24, style: .continuous)
                        .stroke(Color.white.opacity(0.14), lineWidth: 0.9)
                )
                .shadow(color: .black.opacity(0.45), radius: 18, x: 0, y: 10)
        )
        .padding(.horizontal, 12)
    }

    private var bottomNavigationDeck: some View {
        VStack(alignment: .leading, spacing: 11) {
            if let nav = app.navigation.activeNav {
                // 导航进行中底部精简面板：后续转向横滑 + 结束按钮
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(nav.steps.dropFirst(nav.currentStepIndex).prefix(5)) { step in
                            HStack(spacing: 6) {
                                Image(systemName: step.direction.sfSymbol)
                                    .font(.system(size: 12, weight: .bold))
                                    .foregroundColor(GlacierTheme.opticalCyan)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(step.instruction)
                                        .font(.system(size: 11.5, weight: .semibold))
                                        .foregroundColor(.white)
                                        .lineLimit(1)
                                    Text(TurnByTurnNavigationService.formatMeters(step.distanceMeters))
                                        .font(.system(size: 10, design: .monospaced))
                                        .foregroundColor(.white.opacity(0.65))
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.white.opacity(0.09)))
                        }
                    }
                }

                Button {
                    app.stopTurnNavigation()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "xmark.circle.fill")
                        Text("结束导航并关闭后台定位")
                    }
                    .font(.system(size: 14, weight: .bold))
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color(red: 0.86, green: 0.24, blue: 0.26)))
                }
                .buttonStyle(.plain)
            } else {
                // 搜索与规划控制卡
                HStack(spacing: 8) {
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(.white.opacity(0.6))
                        TextField("", text: $stationSearch.queryText, prompt: Text("搜目的地（如：三里屯 / 朝阳公园）").foregroundColor(.white.opacity(0.45)))
                            .font(.system(size: 14, weight: .medium))
                            .foregroundColor(.white)
                            .submitLabel(.search)
                            .onSubmit { stationSearch.searchNow() }
                        if !stationSearch.queryText.isEmpty {
                            Button {
                                stationSearch.queryText = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundColor(.white.opacity(0.45))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.white.opacity(0.11)))

                    if !stationSearch.queryText.isEmpty {
                        Button("搜索") { stationSearch.searchNow() }
                            .font(.system(size: 13, weight: .bold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(GlacierTheme.opticalBlue))
                            .buttonStyle(.plain)
                    }
                }

                // 出行方式切换
                HStack(spacing: 8) {
                    ForEach(NavTransportMode.allCases) { m in
                        let selected = navMode == m
                        Button {
                            navMode = m
                            if let place = app.navigation.previewDestination {
                                app.navigation.previewRoute(to: place, mode: m)
                            }
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: m == .walking ? "bicycle" : "scooter")
                                    .font(.system(size: 11.5, weight: .bold))
                                Text(m.rawValue)
                                    .font(.system(size: 12, weight: .semibold))
                            }
                            .foregroundColor(selected ? .white : .white.opacity(0.68))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .background(
                                RoundedRectangle(cornerRadius: 11, style: .continuous)
                                    .fill(selected ? GlacierTheme.opticalBlue : Color.white.opacity(0.08))
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }

                if stationSearch.isSearching || app.navigation.isCalculatingRoute {
                    HStack(spacing: 8) {
                        ProgressView().tint(.white)
                        Text(app.navigation.isCalculatingRoute ? "正在规划高德/Apple 路线…" : "正在检索地点…")
                            .font(.caption)
                            .foregroundColor(.white.opacity(0.75))
                    }
                }

                if let err = stationSearch.errorMessage ?? app.navigation.routeError {
                    Text(err)
                        .font(.caption)
                        .foregroundColor(.orange)
                }

                // 已有预览目的地时显示醒目「开始骑行导航」按钮
                if let dest = app.navigation.previewDestination, !app.navigation.previewSteps.isEmpty {
                    Button {
                        app.startTurnNavigation(to: dest, mode: navMode)
                    } label: {
                        HStack(spacing: 7) {
                            Image(systemName: "location.north.fill")
                            Text("开始导航前往「\(dest.name)」· 仅震手表亮屏")
                                .lineLimit(1)
                        }
                        .font(.system(size: 13.5, weight: .bold))
                        .foregroundColor(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .fill(LinearGradient(colors: [Color(red: 0.11, green: 0.50, blue: 1.0), Color(red: 0.08, green: 0.36, blue: 0.88)], startPoint: .leading, endPoint: .trailing))
                        )
                    }
                    .buttonStyle(.plain)
                }

                // 搜索结果列表（最多显示 3 条避免遮挡地图）
                if !stationSearch.resolvedResults.isEmpty {
                    ScrollView(showsIndicators: false) {
                        VStack(spacing: 8) {
                            ForEach(stationSearch.resolvedResults.prefix(4)) { place in
                                HStack(spacing: 10) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(place.name)
                                            .font(.system(size: 13.5, weight: .bold))
                                            .foregroundColor(.white)
                                            .lineLimit(1)
                                        Text(place.subtitle)
                                            .font(.system(size: 11))
                                            .foregroundColor(.white.opacity(0.62))
                                            .lineLimit(1)
                                    }
                                    Spacer()
                                    if let d = place.formattedDistance {
                                        Text(d)
                                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                                            .foregroundColor(GlacierTheme.mint)
                                    }
                                    Button("路线") {
                                        app.navigation.previewRoute(to: place, mode: navMode)
                                    }
                                    .font(.system(size: 11.5, weight: .semibold))
                                    .foregroundColor(.white)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .background(Capsule().fill(Color.white.opacity(0.16)))
                                    .buttonStyle(.plain)

                                    Button("出发") {
                                        app.startTurnNavigation(to: place, mode: navMode)
                                    }
                                    .font(.system(size: 11.5, weight: .bold))
                                    .foregroundColor(.white)
                                    .padding(.horizontal, 11)
                                    .padding(.vertical, 6)
                                    .background(Capsule().fill(GlacierTheme.opticalBlue))
                                    .buttonStyle(.plain)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 8)
                                .background(RoundedRectangle(cornerRadius: 13, style: .continuous).fill(Color.white.opacity(0.08)))
                            }
                        }
                    }
                    .frame(maxHeight: 165)
                } else if !stationSearch.completions.isEmpty {
                    ScrollView(showsIndicators: false) {
                        VStack(spacing: 6) {
                            ForEach(Array(stationSearch.completions.prefix(4).enumerated()), id: \.offset) { _, comp in
                                Button {
                                    stationSearch.resolveCompletion(comp) { place in
                                        app.navigation.previewRoute(to: place, mode: navMode)
                                    }
                                } label: {
                                    HStack(spacing: 8) {
                                        Image(systemName: "mappin.circle.fill")
                                            .foregroundColor(GlacierTheme.opticalCyan)
                                        VStack(alignment: .leading, spacing: 1) {
                                            Text(comp.title)
                                                .font(.system(size: 13, weight: .semibold))
                                                .foregroundColor(.white)
                                                .lineLimit(1)
                                            if !comp.subtitle.isEmpty {
                                                Text(comp.subtitle)
                                                    .font(.system(size: 10.5))
                                                    .foregroundColor(.white.opacity(0.6))
                                                    .lineLimit(1)
                                            }
                                        }
                                        Spacer()
                                        Image(systemName: "arrow.up.left")
                                            .font(.caption2)
                                            .foregroundColor(.white.opacity(0.45))
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 7)
                                    .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(Color.white.opacity(0.07)))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .frame(maxHeight: 150)
                }

                Text("注：手机端实时展示高德/Apple 路线地图，Redmi Watch 2 固件不支持表端地图渲染，手表端将以极简大箭头转向卡片震动亮屏提醒。")
                    .font(.system(size: 10))
                    .foregroundColor(.white.opacity(0.5))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .fill(Color(red: 0.055, green: 0.075, blue: 0.115).opacity(0.95))
                .overlay(
                    RoundedRectangle(cornerRadius: 24, style: .continuous)
                        .stroke(Color.white.opacity(0.14), lineWidth: 0.9)
                )
                .shadow(color: .black.opacity(0.45), radius: 20, x: 0, y: 10)
        )
    }

    // MARK: - 2. 坐车防过站（地铁倒计时 + 公交站点 GPS 围栏）

    private var transitGuardListView: some View {
        List {
            if let ride = app.transit.activeRide {
                Section(header: Text("当前坐车行程进行中")) {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Image(systemName: ride.mode == .geofence ? "location.circle.fill" : "tram.fill")
                                .font(.headline.weight(.bold))
                                .foregroundColor(GlacierTheme.stageREM)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("前往 · \(ride.destinationName)")
                                    .font(.headline.weight(.heavy))
                                    .foregroundColor(.white)
                                Text("\(ride.lineHint) · \(ride.mode.rawValue)")
                                    .font(.caption)
                                    .foregroundColor(.white.opacity(0.72))
                            }
                            Spacer()
                            Text(app.transit.remainingText)
                                .font(.subheadline.weight(.heavy))
                                .monospacedDigit()
                                .foregroundColor(GlacierTheme.mint)
                        }

                        ProgressView(value: app.transit.progressFraction)
                            .tint(GlacierTheme.stageREM)

                        Text("到站前将发加密通知震动手表；出闸抬腕直接刷表内 NFC 交通卡。")
                            .font(.caption)
                            .foregroundColor(.white.opacity(0.76))

                        Button(role: .destructive) {
                            app.stopTransitRide()
                        } label: {
                            Text("我已下车 · 结束本次提醒")
                                .font(.subheadline.weight(.bold))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 8)
                                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.white.opacity(0.14)))
                                .foregroundColor(GlacierTheme.coral)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(14)
                    .background(
                        RoundedRectangle(cornerRadius: 20, style: .continuous)
                            .fill(Color(red: 0.067, green: 0.094, blue: 0.153))
                    )
                    .listRowInsets(EdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12))
                    .listRowBackground(Color.clear)
                }
            }

            Section(header: Text("Apple 地图搜站（自动建 GPS 围栏）")) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundColor(.secondary)
                    TextField("搜地铁站 / 公交站（如：国贸地铁站）", text: $stationSearch.queryText)
                        .submitLabel(.search)
                        .onSubmit { stationSearch.searchNow() }
                    if !stationSearch.queryText.isEmpty {
                        Button("搜索") { stationSearch.searchNow() }
                            .font(.footnote.weight(.bold))
                            .foregroundColor(GlacierTheme.deepBlue)
                            .buttonStyle(.plain)
                    }
                }

                Stepper("到站围栏半径：\(Int(searchRadiusMeters)) 米", value: $searchRadiusMeters, in: 300.0...2000.0, step: 100.0)
                    .font(.subheadline)

                ForEach(stationSearch.resolvedResults) { place in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(place.name).font(.subheadline.weight(.bold))
                                Text(place.subtitle).font(.caption).foregroundColor(.secondary).lineLimit(1)
                            }
                            Spacer()
                            if let d = place.formattedDistance {
                                Text(d).font(.caption.weight(.bold)).foregroundColor(GlacierTheme.mint)
                            }
                        }
                        HStack(spacing: 10) {
                            Button {
                                let stop = SavedTransitStop(name: place.name, lineHint: "Apple 地图围栏", defaultMinutes: 25, latitude: place.latitude, longitude: place.longitude, radiusMeters: searchRadiusMeters)
                                app.startTransitGeofence(stop: stop)
                                dismiss()
                            } label: {
                                Label("开启围栏提醒", systemImage: "location.circle.fill")
                                    .font(.caption.weight(.bold))
                                    .foregroundColor(.white)
                                    .padding(.horizontal, 11)
                                    .padding(.vertical, 6)
                                    .background(Capsule().fill(GlacierTheme.accentBlue))
                            }
                            .buttonStyle(.plain)

                            Button {
                                app.transit.addSavedStop(name: place.name, lineHint: "Apple 地图站点", defaultMinutes: 25, useCurrentLocation: false, radiusMeters: searchRadiusMeters, explicitLatitude: place.latitude, explicitLongitude: place.longitude)
                                app.showToast("已收藏站点「\(place.name)」", icon: "mappin.and.ellipse")
                            } label: {
                                Label("存为常用", systemImage: "bookmark.fill")
                                    .font(.caption.weight(.semibold))
                                    .foregroundColor(GlacierTheme.deepBlue)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .background(Capsule().fill(GlacierTheme.accentBlue.opacity(0.14)))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }

            Section(header: Text("地铁隧道倒计时（无 GPS 也稳震）")) {
                TextField("下车站名（例如：国贸站 / 西二旗）", text: $destinationName)
                Picker("交通方式", selection: $lineHint) {
                    Text("地铁").tag("地铁")
                    Text("公交").tag("公交")
                    Text("班车").tag("班车")
                    Text("高铁").tag("高铁")
                }
                .pickerStyle(.segmented)

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(quickPresets, id: \.self) { m in
                            Button("\(m) 分钟") { minutes = m }
                                .font(.caption.weight(.bold))
                                .foregroundColor(minutes == m ? .white : GlacierTheme.deepBlue)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(Capsule().fill(minutes == m ? GlacierTheme.accentBlue : GlacierTheme.accentBlue.opacity(0.14)))
                                .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 2)
                }

                Stepper("预计耗时：\(minutes) 分钟", value: $minutes, in: 2...180, step: 1)
                Stepper("提前预警：\(leadMinutes) 分钟", value: $leadMinutes, in: 1...15, step: 1)

                Button {
                    let target = destinationName.trimmingCharacters(in: .whitespacesAndNewlines)
                    app.startTransitCountdown(
                        destination: target.isEmpty ? "目标车站" : target,
                        lineHint: lineHint,
                        minutes: minutes,
                        leadMinutes: min(leadMinutes, max(1, minutes - 1))
                    )
                    dismiss()
                } label: {
                    Label("开启地铁防过站倒计时", systemImage: "tram.fill")
                        .font(.subheadline.weight(.bold))
                        .foregroundColor(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(GlacierTheme.accentBlue))
                }
                .buttonStyle(.plain)
            }
        }
    }
}
