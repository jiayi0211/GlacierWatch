import SwiftUI

/// 原生 SwiftUI `TabView` 保留 iOS 26 系统级 Liquid Glass 底栏与滚动柔化，
/// 顶部浮动行程胶囊采用 Dinggao Obsidian Optical Island 精密光学材质。
struct MainContainerView: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @EnvironmentObject private var app: AppState

    var body: some View {
        ZStack(alignment: .top) {
            TabView(selection: $app.selectedTab) {
                OverviewTabView()
                    .tabItem {
                        Label(MainTab.overview.title, systemImage: MainTab.overview.systemImage)
                    }
                    .tag(MainTab.overview)

                HealthSleepTabView()
                    .tabItem {
                        Label(MainTab.health.title, systemImage: MainTab.health.systemImage)
                    }
                    .tag(MainTab.health)

                ControlWatchfaceTabView()
                    .tabItem {
                        Label(MainTab.control.title, systemImage: MainTab.control.systemImage)
                    }
                    .tag(MainTab.control)
            }
            .tint(GlacierTheme.opticalBlue)
            .safeAreaInset(edge: .top, spacing: 0) {
                if let nav = app.navigation.activeNav {
                    navTurnIslandCapsule(nav: nav)
                        .padding(.horizontal, 16)
                        .padding(.top, 4)
                        .padding(.bottom, 6)
                        .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
                } else if let ride = app.transit.activeRide {
                    transitIslandCapsule(ride: ride)
                        .padding(.horizontal, 16)
                        .padding(.top, 4)
                        .padding(.bottom, 6)
                        .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
                }
            }

            // Floating Precision Optical Toast
            if let message = app.toastMessage {
                HStack(spacing: 8) {
                    Circle()
                        .fill(GlacierTheme.opticalCyan)
                        .frame(width: 6, height: 6)
                    Image(systemName: app.toastIcon)
                        .font(.footnote.weight(.medium))
                        .foregroundColor(.white.opacity(0.88))
                    Text(message)
                        .font(.footnote.weight(.medium))
                        .foregroundColor(.white)
                        .lineLimit(2)
                }
                .padding(.horizontal, 15)
                .padding(.vertical, 10)
                .background(
                    Capsule()
                        .fill(Color(red: 0.055, green: 0.067, blue: 0.090).opacity(reduceTransparency ? 1.0 : 0.95))
                        .overlay(
                            Capsule().stroke(
                                LinearGradient(
                                    colors: [GlacierTheme.opticalCyan.opacity(0.35), Color.white.opacity(0.10)],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                ),
                                lineWidth: 0.75
                            )
                        )
                        .shadow(color: Color.black.opacity(0.32), radius: 16, x: 0, y: 8)
                )
                .padding(.horizontal, 20)
                .padding(.top, app.hasActiveTripOverlay ? 74 : 10)
                .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
                .zIndex(50)
            }
        }
        .animation(reduceMotion ? .easeOut(duration: 0.15) : .spring(response: 0.34, dampingFraction: 1.0), value: app.toastMessage)
        .animation(reduceMotion ? .easeOut(duration: 0.15) : .spring(response: 0.34, dampingFraction: 1.0), value: app.hasActiveTripOverlay)
        .sheet(isPresented: $app.showPairingSheet) {
            PairingAuthSheet()
                .environmentObject(app)
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $app.showBreathingSheet) {
            BreathingGuideSheet()
                .environmentObject(app)
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $app.showTransitSheet) {
            TransitReminderSheet()
                .environmentObject(app)
                .presentationDragIndicator(.visible)
        }
        #if ENABLE_PROTOCOL_LAB
        .sheet(isPresented: $app.showLabSheet) {
            ProtocolLabSheet()
                .environmentObject(app)
                .presentationDragIndicator(.visible)
        }
        #endif
        .alert(
            app.healthDataSource == .appleHealthHistory ? "当前数据来自 Apple 健康回读" : "当前为本地预览示例数据",
            isPresented: $app.showDemoHealthWriteAlert
        ) {
            Button(app.healthDataSource == .appleHealthHistory ? "刷新读取 Apple 健康最新数据（推荐）" : "授权并读取我的 Apple 健康真实数据（推荐）") {
                app.testHealthKitAuthorizationOnly()
            }
            Button("仍向 Apple 健康写入当前汇总") {
                app.commitHealthBundleNow()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text(
                app.healthDataSource == .appleHealthHistory
                    ? "当前页面展示的是刚从你手机 Apple 健康读回的真实记录，无需重复写回。若需更新请直接刷新读取；待手表蓝牙直连拿到新体征后再回写。"
                    : "尚未读取真实健康记录。点推荐项可先授权并直接读取你 iPhone 里的真实睡眠、心率、步数与 28 日负荷，绝不写入假数据。"
            )
        }
    }

    // MARK: - Dinggao Obsidian Optical Island (Turn-by-Turn Navigation)

    private func navTurnIslandCapsule(nav: ActiveTurnNavigation) -> some View {
        let progress = nav.totalDistanceMeters > 10
            ? min(1.0, max(0.05, 1.0 - nav.remainingDistanceMeters / nav.totalDistanceMeters))
            : 0.15

        return VStack(spacing: 7) {
            HStack(spacing: 11) {
                Button {
                    app.showTransitSheet = true
                } label: {
                    HStack(spacing: 11) {
                        ZStack {
                            Circle()
                                .fill(GlacierTheme.opticalBlue.opacity(0.20))
                                .frame(width: 32, height: 32)
                                .overlay(Circle().stroke(GlacierTheme.opticalCyan.opacity(0.45), lineWidth: 0.75))
                            Image(systemName: nav.currentDirection.sfSymbol)
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundColor(GlacierTheme.opticalCyan)
                        }

                        VStack(alignment: .leading, spacing: 1.5) {
                            Text(nav.currentHeadline)
                                .font(.subheadline.weight(.semibold))
                                .foregroundColor(.white)
                                .lineLimit(1)
                            HStack(spacing: 5) {
                                Circle().fill(GlacierTheme.opticalCyan).frame(width: 4.5, height: 4.5)
                                Text("\(nav.destinationName) · 剩余 \(TurnByTurnNavigationService.formatMeters(nav.remainingDistanceMeters))")
                                    .font(.caption2.weight(.medium))
                                    .monospacedDigit()
                                    .foregroundColor(.white.opacity(0.68))
                                    .lineLimit(1)
                            }
                        }

                        Spacer()
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Button {
                    app.stopTurnNavigation()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(.white.opacity(0.65))
                        .frame(width: 28, height: 28)
                        .background(Circle().fill(Color.white.opacity(0.08)))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("结束锁屏导航")
            }

            // Hairline sapphire progress beam
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.12))
                    Capsule()
                        .fill(LinearGradient(colors: [GlacierTheme.opticalBlue, GlacierTheme.opticalCyan], startPoint: .leading, endPoint: .trailing))
                        .frame(width: max(8, geo.size.width * CGFloat(progress)))
                }
            }
            .frame(height: 2.5)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(obsidianIslandSurface)
    }

    // MARK: - Dinggao Obsidian Optical Island (Commute Transit Geofence)

    private func transitIslandCapsule(ride: ActiveTransitRide) -> some View {
        VStack(spacing: 7) {
            HStack(spacing: 11) {
                Button {
                    app.showTransitSheet = true
                } label: {
                    HStack(spacing: 10) {
                        ZStack {
                            Circle()
                                .fill(GlacierTheme.opticalBlue.opacity(0.18))
                                .frame(width: 30, height: 30)
                                .overlay(Circle().stroke(GlacierTheme.opticalCyan.opacity(0.40), lineWidth: 0.7))
                            Image(systemName: ride.mode == .geofence ? "location.north.fill" : "tram")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundColor(GlacierTheme.opticalCyan)
                        }

                        VStack(alignment: .leading, spacing: 1.5) {
                            Text("前往 \(ride.destinationName)")
                                .font(.footnote.weight(.semibold))
                                .foregroundColor(.white)
                                .lineLimit(1)
                            Text("\(ride.lineHint) · 到站震表")
                                .font(.caption2.weight(.medium))
                                .foregroundColor(.white.opacity(0.66))
                        }

                        Spacer()

                        Text(app.transit.remainingText)
                            .font(.system(size: 13, weight: .semibold, design: .monospaced))
                            .foregroundColor(GlacierTheme.opticalCyan)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Button {
                    app.stopTransitRide()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(.white.opacity(0.65))
                        .frame(width: 28, height: 28)
                        .background(Circle().fill(Color.white.opacity(0.08)))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("结束坐车提醒")
            }

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.12))
                    Capsule()
                        .fill(LinearGradient(colors: [GlacierTheme.opticalBlue, GlacierTheme.opticalCyan], startPoint: .leading, endPoint: .trailing))
                        .frame(width: max(8, geo.size.width * CGFloat(app.transit.progressFraction)))
                }
            }
            .frame(height: 2.5)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(obsidianIslandSurface)
    }

    private var obsidianIslandSurface: some View {
        ZStack {
            if !reduceTransparency {
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .fill(.ultraThinMaterial)
            }
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(Color(red: 0.043, green: 0.055, blue: 0.078).opacity(reduceTransparency ? 1.0 : 0.93))
        }
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .stroke(
                    LinearGradient(
                        colors: [GlacierTheme.opticalCyan.opacity(0.38), Color.white.opacity(0.08), Color.white.opacity(0.12)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 0.85
                )
        )
        .shadow(color: Color.black.opacity(0.36), radius: 18, x: 0, y: 8)
    }
}
