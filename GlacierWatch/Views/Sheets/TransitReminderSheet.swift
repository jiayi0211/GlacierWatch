import SwiftUI

/// 出行导航 · 锁屏推表中心：
/// 1. 锁屏转向导航（Apple 地图 MKDirections 算路 + 后台 GPS + 手表 ANCS 左转/右转/直行/掉头强震提示）
/// 2. 坐车防过站（地铁隧道倒计时 + 公交 Apple 地图 GPS 围栏 + 常用站点）
struct TransitReminderSheet: View {
    enum SheetMode: String, CaseIterable, Identifiable {
        case turnNav = "锁屏转向导航"
        case transit = "坐车防过站"
        var id: String { rawValue }
    }

    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var app: AppState

    @StateObject private var stationSearch = TransitStationSearchService()
    @State private var sheetMode: SheetMode = .turnNav
    @State private var navMode: NavTransportMode = .walking
    @State private var searchRadiusMeters: Double = 700

    @State private var destinationName: String = ""
    @State private var lineHint: String = "地铁"
    @State private var minutes: Int = 20
    @State private var leadMinutes: Int = 5

    @State private var newStopName: String = ""
    @State private var newStopMinutes: Int = 25
    @State private var newStopRadius: Double = 700
    @State private var useCurrentGPS: Bool = true

    private let quickPresets: [Int] = [10, 15, 20, 30, 45]

    var body: some View {
        NavigationStack {
            List {
                Section {
                    OpticalSegmentedCapsule(
                        items: SheetMode.allCases,
                        selection: $sheetMode,
                        title: \.rawValue
                    )
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                }

                if sheetMode == .turnNav {
                    turnByTurnSections
                } else {
                    transitGuardSections
                }
            }
            .navigationTitle(sheetMode == .turnNav ? "锁屏转向导航" : "坐车防过站")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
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

    // MARK: - 1. 锁屏转向导航（左转 / 右转 / 直行 推表）

    @ViewBuilder
    private var turnByTurnSections: some View {
        if let nav = app.navigation.activeNav {
            Section(header: Text("锁屏导航进行中（可直接锁屏放兜里）")) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 12) {
                        Image(systemName: nav.currentDirection.sfSymbol)
                            .font(.system(size: 28, weight: .heavy))
                            .foregroundColor(GlacierTheme.mint)
                            .frame(width: 48, height: 48)
                            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(GlacierTheme.mint.opacity(0.18)))

                        VStack(alignment: .leading, spacing: 3) {
                            Text(nav.currentHeadline)
                                .font(.title3.weight(.heavy))
                                .foregroundColor(.white)
                            Text(nav.currentDetail)
                                .font(.caption)
                                .foregroundColor(.white.opacity(0.78))
                                .lineLimit(2)
                        }
                    }

                    HStack {
                        Text("目的地：\(nav.destinationName)")
                        Spacer()
                        Text("预计 \(max(1, Int((nav.remainingTimeSeconds / 60).rounded()))) 分钟")
                            .foregroundColor(GlacierTheme.stageREM)
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundColor(.white.opacity(0.84))

                    Button(role: .destructive) {
                        app.stopTurnNavigation()
                    } label: {
                        Text("结束导航（立即关闭后台定位）")
                            .font(.subheadline.weight(.bold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 9)
                            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.white.opacity(0.14)))
                            .foregroundColor(GlacierTheme.coral)
                    }
                    .buttonStyle(.plain)
                }
                .padding(14)
                .background(
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .fill(Color(red: 0.05, green: 0.09, blue: 0.16))
                )
                .listRowInsets(EdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12))
                .listRowBackground(Color.clear)
            }

            Section(header: Text("后续转向预览")) {
                ForEach(nav.steps.dropFirst(nav.currentStepIndex).prefix(5)) { step in
                    HStack(spacing: 10) {
                        Text(step.direction.arrowEmoji)
                            .font(.title3)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(step.instruction)
                                .font(.subheadline.weight(.semibold))
                            Text(TurnByTurnNavigationService.formatMeters(step.distanceMeters))
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                }
            }
        }

        Section(
            header: Text("骑行纯手表静默模式"),
            footer: Text("开启后：蓝牙加密直推手表屏幕卡片，无需锁屏、不在手机弹横幅；骑车挂手机在车把或揣兜里时，仅 Redmi Watch 2 震动亮屏显示箭头与路名。")
        ) {
            Toggle(
                "仅推手表震动亮屏（手机零弹窗·骑行推荐）",
                isOn: Binding(
                    get: { app.navigation.watchOnlySilentOnPhone },
                    set: { app.navigation.watchOnlySilentOnPhone = $0 }
                )
            )
                .tint(GlacierTheme.mint)
                .font(.subheadline.weight(.semibold))
        }

        Section(
            header: Text("搜目的地（Apple 地图 · 国内高德路线）"),
            footer: Text("说明：内置免费 Apple 地图（国内走高德底层数据）+ 后台高精度 GPS；每个路口提前 85–150m 与临近 24–45m 自动经 XiaomiBleProtocolV1 加密通道 (7,0) 在 Redmi Watch 2 上亮屏强震提示「⬅️左转 / ➡️右转 / ⬆️直行」。")
        ) {
            Picker("出行方式", selection: $navMode) {
                ForEach(NavTransportMode.allCases) { m in
                    Text(m.rawValue).tag(m)
                }
            }
            .pickerStyle(.segmented)

            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundColor(.secondary)
                TextField("输入目的地（如：三里屯 / 朝阳公园）", text: $stationSearch.queryText)
                    .submitLabel(.search)
                    .onSubmit { stationSearch.searchNow() }
                if !stationSearch.queryText.isEmpty {
                    Button("搜索") { stationSearch.searchNow() }
                        .font(.footnote.weight(.bold))
                        .foregroundColor(GlacierTheme.deepBlue)
                        .buttonStyle(.plain)
                }
            }

            if stationSearch.isSearching || app.navigation.isCalculatingRoute {
                HStack(spacing: 8) {
                    ProgressView()
                    Text(app.navigation.isCalculatingRoute ? "正在规划路线与转向节点…" : "正在检索 Apple 地图地点…")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
            }

            if let err = stationSearch.errorMessage ?? app.navigation.routeError {
                Text(err)
                    .font(.footnote)
                    .foregroundColor(.orange)
            }

            ForEach(stationSearch.resolvedResults) { place in
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(place.name)
                                .font(.subheadline.weight(.bold))
                            Text(place.subtitle)
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                        }
                        Spacer()
                        if let distText = place.formattedDistance {
                            Text(distText)
                                .font(.caption.weight(.bold))
                                .foregroundColor(GlacierTheme.mint)
                        }
                    }

                    HStack(spacing: 10) {
                        Button {
                            app.startTurnNavigation(to: place, mode: navMode)
                            dismiss()
                        } label: {
                            Label("开始骑行导航（仅震手表亮屏）", systemImage: "arrow.triangle.turn.up.right.diamond.fill")
                                .font(.caption.weight(.bold))
                                .foregroundColor(.white)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .background(Capsule().fill(GlacierTheme.accentBlue))
                        }
                        .buttonStyle(.plain)

                        Button {
                            app.navigation.previewRoute(to: place, mode: navMode)
                        } label: {
                            Text("预览路线")
                                .font(.caption.weight(.semibold))
                                .foregroundColor(GlacierTheme.deepBlue)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 7)
                                .background(Capsule().fill(GlacierTheme.accentBlue.opacity(0.14)))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.vertical, 3)
            }

            if stationSearch.resolvedResults.isEmpty && !stationSearch.completions.isEmpty {
                ForEach(Array(stationSearch.completions.enumerated()), id: \.offset) { _, comp in
                    Button {
                        stationSearch.resolveCompletion(comp) { place in
                            app.navigation.previewRoute(to: place, mode: navMode)
                        }
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "mappin.circle.fill")
                                .foregroundColor(GlacierTheme.accentBlue)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(comp.title)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundColor(.primary)
                                if !comp.subtitle.isEmpty {
                                    Text(comp.subtitle)
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            Spacer()
                            Image(systemName: "arrow.up.left")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                }
            }
        }

        if let dest = app.navigation.previewDestination, !app.navigation.previewSteps.isEmpty, app.navigation.activeNav == nil {
            Section(header: Text("路线预览：\(dest.name)（\(TurnByTurnNavigationService.formatMeters(app.navigation.previewTotalDistance)) · 约 \(max(1, Int((app.navigation.previewExpectedTime / 60).rounded()))) 分钟）")) {
                ForEach(app.navigation.previewSteps.prefix(6)) { step in
                    HStack(spacing: 10) {
                        Text(step.direction.arrowEmoji)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(step.instruction).font(.footnote.weight(.semibold))
                            Text(TurnByTurnNavigationService.formatMeters(step.distanceMeters)).font(.caption2).foregroundColor(.secondary)
                        }
                    }
                }
            }
        }

        Section(
            header: Text("在家实测手表转向显示"),
            footer: Text("点一下立即通过蓝牙加密直推一条模拟转向卡片（依次循环：⬆️直行 → ➡️80米右转 → ➡️立即右转 → ⬅️50米左转 → ↩️掉头 → 🏁到达），无需锁屏、不在手机弹横幅，直接测试手表震动亮屏显示效果。")
        ) {
            Button {
                app.sendDemoTurnPromptToWatch()
            } label: {
                Label("发送一条模拟转向到手表（免手机弹窗 · 直亮表屏）", systemImage: "applewatch.radiowaves.left.and.right")
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(GlacierTheme.mint)
            }
        }
    }

    // MARK: - 2. 坐车防过站（地铁倒计时 + 公交站点 GPS 围栏）

    @ViewBuilder
    private var transitGuardSections: some View {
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

                    Text("到站前将发 iOS 时效性通知经 ANCS 震动手表；出闸抬腕直接刷表内 NFC 交通卡。")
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
            Stepper("提前预提醒：到站前 \(leadMinutes) 分钟", value: $leadMinutes, in: 1...15, step: 1)

            Button {
                let name = destinationName.trimmingCharacters(in: .whitespacesAndNewlines)
                app.startTransitCountdown(destination: name.isEmpty ? "目标下车站" : name, lineHint: lineHint, minutes: minutes, leadMinutes: leadMinutes)
                dismiss()
            } label: {
                Label("开启倒计时提醒（到站震表）", systemImage: "bell.and.waves.left.and.right.fill")
                    .font(.subheadline.weight(.bold))
                    .frame(maxWidth: .infinity)
                    .foregroundColor(GlacierTheme.deepBlue)
            }
        }

        Section(header: Text("常用站点")) {
            ForEach(app.transit.savedStops) { stop in
                HStack(spacing: 10) {
                    Button {
                        app.startTransitGeofence(stop: stop)
                        dismiss()
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(stop.name).font(.subheadline.weight(.bold)).foregroundColor(.primary)
                                Text(stop.hasCoordinate ? "GPS \(Int(stop.radiusMeters))m" : "\(stop.defaultMinutes)分")
                                    .font(.caption2.weight(.bold))
                                    .foregroundColor(stop.hasCoordinate ? GlacierTheme.mint : GlacierTheme.accentBlue)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Capsule().fill((stop.hasCoordinate ? GlacierTheme.mint : GlacierTheme.accentBlue).opacity(0.14)))
                            }
                            Text(stop.lineHint).font(.caption).foregroundColor(.secondary)
                        }
                    }
                    .buttonStyle(.plain)

                    Spacer()

                    Button(stop.hasCoordinate ? "更新坐标" : "定坐标") {
                        if app.transit.bindCurrentLocation(to: stop.id) {
                            app.showToast("已将当前位置绑定到「\(stop.name)」", icon: "mappin.and.ellipse")
                        } else {
                            app.showToast("正在获取当前定位，请 2 秒后再点一次", icon: "location.fill")
                        }
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundColor(GlacierTheme.appleIndigo)
                    .buttonStyle(.plain)
                }
                .swipeActions(edge: .trailing) {
                    Button(role: .destructive) {
                        app.transit.removeSavedStop(stop)
                    } label: {
                        Label("删除", systemImage: "trash")
                    }
                }
            }
        }
    }
}
