import SwiftUI
import UniformTypeIdentifiers

struct ControlWatchfaceTabView: View {
    @Environment(\.colorScheme) private var scheme
    @EnvironmentObject private var app: AppState

    @State private var newKeywordInput: String = ""
    @State private var smsTestSample: String = "【某商城】限时特惠满300减80优惠券已到账，拒收请回T退订"
    @State private var alarmEditorMode: AlarmEditorMode? = nil
    @State private var showBodyProfileSheet: Bool = false
    @State private var showWatchfaceFileImporter: Bool = false
    @State private var showWatchfaceStudioSheet: Bool = false

    var body: some View {
        NavigationStack {
            ZStack {
                GlacierTheme.pageBackground(scheme)

                ScrollView(showsIndicators: false) {
                    VStack(spacing: 14) {
                        // Optical Refractive 3-Way Segmented Capsule (Dinggao Style)
                        OpticalSegmentedCapsule(
                            items: ControlSubTab.allCases,
                            selection: $app.selectedControlSubTab,
                            title: \.rawValue
                        )

                        switch app.selectedControlSubTab {
                        case .commute:
                            transitGuardCard
                            watchfaceCard
                            nfcTransitCard
                            calendarSyncCard

                        case .filter:
                            appMessageFilterCard
                            smsFilterCard

                        case .device:
                            smartRemindersCard
                            alarmsCard
                            sensorsAndProfileCard

                            #if ENABLE_PROTOCOL_LAB
                            Button {
                                app.showLabSheet = true
                            } label: {
                                HStack {
                                    Image(systemName: "terminal.fill").font(.system(size: 13))
                                    Text("协议与抓包实验室（T-01 枚举校准 / BLE 日志）").font(.system(size: 12, weight: .semibold))
                                    Spacer()
                                    Text("进入 ›").font(.system(size: 12, weight: .semibold))
                                }
                                .foregroundColor(.secondary)
                                .padding(.horizontal, 15)
                                .padding(.vertical, 13)
                                .background(
                                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                                        .fill(GlacierTheme.cardFill(scheme))
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 18, style: .continuous)
                                                .stroke(GlacierTheme.cardBorder(scheme), style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
                                        )
                                )
                            }
                            .buttonStyle(.plain)
                            #endif
                        }

                        Spacer(minLength: 24)
                    }
                    .padding(.horizontal, 18)
                    .padding(.top, 4)
                }
                .refreshable {
                    await app.performFullSyncAsync()
                }
            }
            .navigationTitle("过滤与控制")
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        app.showPairingSheet = true
                    } label: {
                        Label("配对", systemImage: "dot.radiowaves.left.and.right")
                            .font(.system(size: 13, weight: .semibold))
                    }
                }
            }
        }
        .sheet(isPresented: $showWatchfaceStudioSheet) {
            WatchfaceStudioSheet()
                .environmentObject(app)
        }
        .sheet(item: $alarmEditorMode) { mode in
            AlarmEditorSheet(mode: mode)
                .environmentObject(app)
        }
        .fileImporter(
            isPresented: $showWatchfaceFileImporter,
            allowedContentTypes: [.data],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                if let url = urls.first {
                    app.installWatchfaceBinary(from: url)
                }
            case .failure(let err):
                app.showToast("选择表盘文件取消：\(err.localizedDescription)", icon: "exclamationmark.triangle.fill")
            }
        }
        .sheet(isPresented: $showBodyProfileSheet) {
            NavigationView {
                Form {
                    Section(header: Text("个人体能参数（用于手表校准 VO2max 与热量）")) {
                        Stepper("身高：\(app.settings.bodyProfile.heightCm) cm", value: $app.settings.bodyProfile.heightCm, in: 120...220)
                        Stepper("体重：\(String(format: "%.0f", app.settings.bodyProfile.weightKg)) kg", value: $app.settings.bodyProfile.weightKg, in: 30.0...160.0, step: 1.0)
                        Stepper("出生年份：\(app.settings.bodyProfile.birthYear)", value: $app.settings.bodyProfile.birthYear, in: 1940...2018)
                        Picker("性别", selection: $app.settings.bodyProfile.isMale) {
                            Text("男").tag(true)
                            Text("女").tag(false)
                        }
                        .pickerStyle(.segmented)
                    }
                    Section(header: Text("心率安全阈值")) {
                        Stepper("高心率预警：\(app.settings.highHeartRateAlertBPM) bpm", value: $app.settings.highHeartRateAlertBPM, in: 100...180, step: 5)
                    }
                }
                .navigationTitle("体能档案与阈值")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("关闭") { showBodyProfileSheet = false }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("保存并同步") {
                            app.syncUserBodyProfile()
                            app.syncHealthMonitors()
                            showBodyProfileSheet = false
                        }
                    }
                }
            }
            .navigationViewStyle(.stack)
        }
    }

    // MARK: - 1. ANCS Message Whitelist

    private var appMessageFilterCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("手表消息过滤（ANCS 白名单）", systemImage: "bell.badge.fill")
                    .font(.system(size: 13.5, weight: .bold))
                    .foregroundColor(GlacierTheme.deepBlue)
                Spacer()
                Text("已放行 \(app.allowedAppCount)/\(app.appNotificationRules.count)")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(.secondary)
            }

            Text("使用 K65 固件实证 bleapi_notification_set_app 下发真实 iOS Bundle ID，未勾选的应用不会震动手表。")
                .font(.system(size: 11))
                .foregroundColor(.secondary)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    presetPill("仅核心（电话/短信/微信/外卖）") { app.applyAppFilterPreset("essential") }
                    presetPill("屏蔽电商与短视频") { app.applyAppFilterPreset("noAds") }
                    presetPill("全部放行") { app.applyAppFilterPreset("all") }
                }
            }

            LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
                ForEach(app.appNotificationRules) { rule in
                    Button {
                        app.toggleAppNotification(rule)
                    } label: {
                        HStack(spacing: 6) {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(rule.displayName)
                                    .font(.system(size: 12.5, weight: .bold))
                                    .foregroundColor(.primary)
                                    .lineLimit(1)
                                Text(rule.id)
                                    .font(.system(size: 8.5, design: .monospaced))
                                    .foregroundColor(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            Spacer(minLength: 2)
                            Image(systemName: rule.isAllowed ? "checkmark.circle.fill" : "circle")
                                .font(.system(size: 16))
                                .foregroundColor(rule.isAllowed ? GlacierTheme.accentBlue : .secondary.opacity(0.4))
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .background(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .fill(rule.isAllowed ? GlacierTheme.accentBlue.opacity(0.10) : Color.secondary.opacity(0.08))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                                        .stroke(rule.isAllowed ? GlacierTheme.accentBlue.opacity(0.35) : Color.clear, lineWidth: 1)
                                )
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .glacierCard()
    }

    // MARK: - 2. iOS Native SMS Spam Filter

    private var smsFilterCard: some View {
        let verdict = app.smsFilterRules.evaluate(body: smsTestSample)

        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("短信过滤（iOS 原生扩展）", systemImage: "message.badge.filled.fill")
                    .font(.system(size: 13.5, weight: .bold))
                    .foregroundColor(GlacierTheme.mint)
                Spacer()
                Text("IdentityLookup")
                    .font(.system(size: 10.5, weight: .bold))
                    .foregroundColor(GlacierTheme.mint)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(GlacierTheme.mint.opacity(0.14)))
            }

            monitorToggleRow(
                title: "拦截广告/营销短信不震手表",
                subtitle: "iPhone 设置 → 信息 → 未知与过滤信息 → 勾选 GlacierWatch",
                isOn: $app.smsFilterRules.isEnabled
            )
            Divider()
            monitorToggleRow(
                title: "验证码 / 取件码强制白名单放行",
                subtitle: "含「验证码、校验码、取件码、动态密码」优先推表",
                isOn: $app.smsFilterRules.otpWhitelistEnabled
            )
            Divider()

            Text("本地拦截关键词（轻点移除）")
                .font(.system(size: 11.5, weight: .bold))

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(app.smsFilterRules.blockedKeywords, id: \.self) { kw in
                        Button {
                            app.removeSMSBlockedKeyword(kw)
                        } label: {
                            HStack(spacing: 4) {
                                Text(kw)
                                Image(systemName: "xmark").font(.system(size: 9, weight: .bold))
                            }
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(GlacierTheme.heartRed)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(Capsule().fill(GlacierTheme.heartRed.opacity(0.11)))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            HStack(spacing: 8) {
                TextField("添加屏蔽词（如：信用卡、双11）", text: $newKeywordInput)
                    .font(.system(size: 12))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(Color.secondary.opacity(0.09)))
                Button("+ 添加") {
                    app.addSMSBlockedKeyword(newKeywordInput)
                    newKeywordInput = ""
                }
                .font(.system(size: 11.5, weight: .bold))
                .foregroundColor(GlacierTheme.deepBlue)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Capsule().fill(GlacierTheme.accentBlue.opacity(0.14)))
            }

            // Built-in Live SMS Filter Tester
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("规则实时测试").font(.system(size: 11.5, weight: .bold))
                    Spacer()
                    Button("测广告") {
                        smsTestSample = "【某商城】限时特惠满300减80优惠券已到账，拒收请回T退订"
                        let v = app.smsFilterRules.evaluate(body: smsTestSample)
                        app.testSMSRuleOnWatch(sample: smsTestSample, verdict: v)
                    }
                    .font(.system(size: 10.5, weight: .semibold))
                    Button("测验证码(震表)") {
                        smsTestSample = "【顺丰速运】您的取件验证码为 482910，5分钟内有效。"
                        let v = app.smsFilterRules.evaluate(body: smsTestSample)
                        app.testSMSRuleOnWatch(sample: smsTestSample, verdict: v)
                    }
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundColor(GlacierTheme.mint)
                }

                TextField("输入任意短信文本测试…", text: $smsTestSample)
                    .font(.system(size: 11.5))
                    .padding(8)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(GlacierTheme.cardFill(scheme)))

                HStack(spacing: 6) {
                    Image(systemName: verdict.isBlocked ? "hand.raised.slash.fill" : "checkmark.circle.fill")
                    switch verdict {
                    case .allow(let reason):
                        Text("放行推表 · \(reason)")
                    case .blockJunk(let matched):
                        Text("静默拦截（命中：\(matched.joined(separator: "、"))）→ 不震手表")
                    }
                }
                .font(.system(size: 11, weight: .bold))
                .foregroundColor(verdict.isBlocked ? GlacierTheme.heartRed : GlacierTheme.mint)
            }
            .padding(10)
            .background(
                RoundedRectangle(cornerRadius: 15, style: .continuous)
                    .fill(Color.secondary.opacity(0.07))
            )
        }
        .glacierCard()
    }

    // MARK: - 3. Watchface, Weather, Side Button, Alarms, Sensors

    private var watchfaceCard: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack {
                Text("手表表盘管理（真机切换 & 刷入）")
                    .font(.system(size: 13.5, weight: .bold))
                Spacer()
                Button {
                    showWatchfaceStudioSheet = true
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "wand.and.stars")
                            .font(.system(size: 10.5, weight: .bold))
                        Text("表盘工坊")
                            .font(.system(size: 11, weight: .bold))
                    }
                    .foregroundColor(.white)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4.5)
                    .background(Capsule().fill(GlacierTheme.deepBlue))
                }
                .buttonStyle(.plain)
                .disabled(app.ble.watchfaceUploadProgress != nil)

                Button {
                    showWatchfaceFileImporter = true
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "plus.circle.fill")
                            .font(.system(size: 10.5, weight: .bold))
                        Text("刷入 .bin")
                            .font(.system(size: 11, weight: .bold))
                    }
                    .foregroundColor(.white)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4.5)
                    .background(Capsule().fill(GlacierTheme.accentBlue))
                }
                .buttonStyle(.plain)
                .disabled(app.ble.watchfaceUploadProgress != nil)

                Button {
                    app.refreshInstalledWatchfaces()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundColor(GlacierTheme.deepBlue)
                        .padding(6)
                        .background(Circle().fill(GlacierTheme.accentBlue.opacity(0.14)))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("刷新真表表盘")
            }

            if let progress = app.ble.watchfaceUploadProgress {
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text(app.ble.watchfaceUploadStatus ?? "正在写入自定义表盘…")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(GlacierTheme.accentBlue)
                        Spacer()
                        Text("\(Int((progress * 100).rounded()))%")
                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                            .foregroundColor(GlacierTheme.accentBlue)
                    }
                    ProgressView(value: progress)
                        .tint(GlacierTheme.accentBlue)
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(GlacierTheme.accentBlue.opacity(0.08)))
            } else if let statusText = app.ble.watchfaceUploadStatus {
                Text(statusText)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.secondary)
            }

            if !app.ble.installedWatchfaces.isEmpty {
                installedWatchfaceListSection
                Divider().opacity(0.5)
            } else {
                Text("连表完成加密握手后自动加载真表内全部已安装表盘；点右上角「刷入 .bin」可直接导入 Redmi Watch 2 第三方 .bin 表盘文件通过 0055 通道写入手表。")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
            }

            HStack {
                Text("首页 3D 舞台预览外观")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundColor(.secondary)
                Spacer()
                Text(app.selectedWatchFace.displayName)
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
            }

            HStack(spacing: 8) {
                ForEach(WatchFaceStyle.allCases) { style in
                    let selected = app.selectedWatchFace == style
                    Button { app.selectWatchFace(style) } label: {
                        VStack(spacing: 6) {
                            WatchAMOLEDFaceView(
                                style: style,
                                batteryPercent: app.dailySnapshot.batteryPercent,
                                heartRate: app.dailySnapshot.currentHeartRate,
                                steps: app.dailySnapshot.todaySteps,
                                weatherText: "\(Int(app.weather.currentWeather.temperatureC.rounded()))°",
                                sleepDurationText: app.activeSleepNight?.compactDuration ?? "--"
                            )
                            .frame(width: 104, height: 128)
                            .scaleEffect(56.0 / 104.0)
                            .frame(width: 56, height: 69)
                            .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 13, style: .continuous)
                                    .stroke(Color.white.opacity(0.12), lineWidth: 0.6)
                            )
                            Text(style.displayName).font(.system(size: 10.5, weight: .semibold)).foregroundColor(.primary).lineLimit(1)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background(
                            RoundedRectangle(cornerRadius: 17, style: .continuous)
                                .fill(selected ? GlacierTheme.accentBlue.opacity(0.14) : Color.secondary.opacity(0.06))
                                .overlay(RoundedRectangle(cornerRadius: 17, style: .continuous).stroke(selected ? GlacierTheme.accentBlue : Color.clear, lineWidth: 1.5))
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .glacierCard()
    }

    private var installedWatchfaceListSection: some View {
        VStack(alignment: .leading, spacing: 7) {
            ForEach(app.ble.installedWatchfaces) { item in
                installedWatchfaceRow(item)
            }
        }
    }

    private func installedWatchfaceRow(_ item: InstalledWatchfaceItem) -> some View {
        Button {
            app.selectInstalledWatchface(item)
        } label: {
            HStack(spacing: 10) {
                Circle()
                    .fill(item.isActive ? GlacierTheme.mint : Color.secondary.opacity(0.28))
                    .frame(width: 8, height: 8)

                VStack(alignment: .leading, spacing: 1.5) {
                    HStack(spacing: 6) {
                        Text(item.displayTitle)
                            .font(.system(size: 13, weight: .bold))
                            .foregroundColor(.primary)
                            .lineLimit(1)
                        if item.isActive {
                            Text("当前使用")
                                .font(.system(size: 9.5, weight: .bold))
                                .foregroundColor(GlacierTheme.mint)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(Capsule().fill(GlacierTheme.mint.opacity(0.14)))
                        }
                    }
                    Text("ID: \(item.id)\(item.canDelete ? " · 用户表盘" : " · 系统内置")")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }

                Spacer()

                if item.canDelete && !item.isActive {
                    Button {
                        app.deleteInstalledWatchface(item)
                    } label: {
                        Image(systemName: "trash")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(GlacierTheme.heartRed.opacity(0.85))
                            .padding(6)
                            .background(Circle().fill(GlacierTheme.heartRed.opacity(0.10)))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("删除用户表盘 \(item.displayTitle)")
                }

                Text(item.isActive ? "已启用" : "切换")
                    .font(.system(size: 11.5, weight: .bold))
                    .foregroundColor(item.isActive ? GlacierTheme.mint : GlacierTheme.deepBlue)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(
                        Capsule()
                            .fill(item.isActive ? GlacierTheme.mint.opacity(0.12) : GlacierTheme.accentBlue.opacity(0.14))
                    )
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 8.5)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(item.isActive ? GlacierTheme.mint.opacity(0.08) : Color.secondary.opacity(0.06))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .stroke(item.isActive ? GlacierTheme.mint.opacity(0.45) : Color.clear, lineWidth: 1)
                    )
            )
        }
        .buttonStyle(.plain)
    }

    private var calendarSyncCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("同步 iPhone 真实日历（EventKit）").font(.system(size: 13.5, weight: .bold))
                    if let next = app.calendar.upcomingEvents.first {
                        Text("下一条：\(next.formattedStart) \(next.title)（共 \(app.calendar.upcomingEvents.count) 条）")
                            .font(.system(size: 10.5))
                            .foregroundColor(GlacierTheme.deepBlue)
                            .lineLimit(1)
                    } else {
                        Text("\(app.calendar.statusText) · 推送未来 3 天日程提醒").font(.system(size: 10.5)).foregroundColor(.secondary)
                    }
                }
                Spacer()
                Button("读取并推表") { app.syncCalendarToWatch() }
                    .font(.system(size: 11.5, weight: .bold))
                    .foregroundColor(GlacierTheme.deepBlue)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 6)
                    .background(Capsule().fill(GlacierTheme.accentBlue.opacity(0.14)))
            }
        }
        .glacierCard()
    }

    private var transitGuardCard: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Label("锁屏转向导航 & 坐车防过站", systemImage: "arrow.triangle.turn.up.right.diamond.fill")
                    .font(.system(size: 13.5, weight: .bold))
                    .foregroundColor(GlacierTheme.deepBlue)
                Spacer()
                Button(app.hasActiveTripOverlay ? "查看行程 ›" : "打开导航 ›") {
                    app.showTransitSheet = true
                }
                .font(.system(size: 11.5, weight: .bold))
                .foregroundColor(GlacierTheme.deepBlue)
            }

            if let nav = app.navigation.activeNav {
                HStack(spacing: 8) {
                    Image(systemName: nav.currentDirection.sfSymbol)
                        .foregroundColor(GlacierTheme.mint)
                    Text("\(nav.currentHeadline) · 去往「\(nav.destinationName)」")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundColor(GlacierTheme.mint)
                        .lineLimit(1)
                    Spacer()
                    Button("结束") { app.stopTurnNavigation() }
                        .font(.system(size: 11.5, weight: .bold))
                        .foregroundColor(GlacierTheme.heartRed)
                }
            } else if let ride = app.transit.activeRide {
                HStack {
                    Text("正在前往「\(ride.destinationName)」· \(app.transit.remainingText)")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(GlacierTheme.mint)
                    Spacer()
                    Button("结束") { app.stopTransitRide() }
                        .font(.system(size: 11, weight: .bold))
                        .foregroundColor(GlacierTheme.heartRed)
                }
            } else {
                Text("骑行纯手表静默导航：通过加密蓝牙直推手表屏幕亮屏强震提示「⬅️左转 / ➡️右转 / ⬆️直行」，无需锁屏、绝不在手机弹通知横幅打扰。")
                    .font(.system(size: 11.5))
                    .foregroundColor(.secondary)

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 7) {
                        Button {
                            app.showTransitSheet = true
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "arrow.turn.up.right").font(.system(size: 10.5))
                                Text("搜目的地转向导航")
                            }
                            .font(.system(size: 11.5, weight: .bold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(Capsule().fill(GlacierTheme.accentBlue))
                        }
                        .buttonStyle(.plain)

                        ForEach(app.transit.savedStops.prefix(3)) { stop in
                            Button {
                                app.startTransitGeofence(stop: stop)
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: stop.hasCoordinate ? "location.fill" : "timer")
                                        .font(.system(size: 10))
                                    Text("\(stop.name) \(stop.hasCoordinate ? "围栏" : "\(stop.defaultMinutes)分")")
                                }
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundColor(GlacierTheme.deepBlue)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(Capsule().fill(GlacierTheme.accentBlue.opacity(0.13)))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
        .glacierCard()
    }

    private let bedtimePresetMinutes: [Int] = [1350, 1380, 1410, 0]
    private let morningPresetMinutes: [Int] = [450, 480, 510, 540]

    private var smartRemindersCard: some View {
        let bedtimeTitle = String(format: "每晚就寝准备提醒 (%02d:%02d)", app.settings.bedtimeReminderHour, app.settings.bedtimeReminderMinute)
        let morningTitle = String(format: "每日早安精力简报 (%02d:%02d)", app.settings.morningBriefHour, app.settings.morningBriefMinute)

        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("智能本地提醒（经 ANCS 震表）", systemImage: "bell.and.waves.left.and.right.fill")
                    .font(.system(size: 13.5, weight: .bold))
                    .foregroundColor(GlacierTheme.mint)
                Spacer()
                Button("测手表震动") {
                    app.triggerTestANCSWatchNotification()
                }
                .font(.system(size: 11, weight: .bold))
                .foregroundColor(GlacierTheme.mint)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(Capsule().fill(GlacierTheme.mint.opacity(0.14)))
            }

            monitorToggleRow(
                title: "手表异常断连防遗落提醒",
                subtitle: "蓝牙意外断开时立即发时效性通知",
                isOn: Binding(get: { app.settings.disconnectAlertEnabled }, set: { app.settings.disconnectAlertEnabled = $0; app.applySmartReminders() })
            )
            Divider()
            monitorToggleRow(
                title: bedtimeTitle,
                subtitle: "提前 30 分钟提醒放下手机，稳住就寝规律分",
                isOn: Binding(get: { app.settings.bedtimeReminderEnabled }, set: { app.settings.bedtimeReminderEnabled = $0; app.applySmartReminders() })
            )
            if app.settings.bedtimeReminderEnabled {
                reminderTimePresetRow(
                    label: "提醒时刻",
                    presets: bedtimePresetMinutes,
                    selectedHour: app.settings.bedtimeReminderHour,
                    selectedMinute: app.settings.bedtimeReminderMinute
                ) { h, m in
                    app.settings.bedtimeReminderHour = h
                    app.settings.bedtimeReminderMinute = m
                    app.applySmartReminders()
                }
            }
            Divider()
            monitorToggleRow(
                title: morningTitle,
                subtitle: "推送昨日睡眠评分、身体电量与今日训练建议",
                isOn: Binding(get: { app.settings.morningBriefEnabled }, set: { app.settings.morningBriefEnabled = $0; app.applySmartReminders() })
            )
            if app.settings.morningBriefEnabled {
                reminderTimePresetRow(
                    label: "推送时刻",
                    presets: morningPresetMinutes,
                    selectedHour: app.settings.morningBriefHour,
                    selectedMinute: app.settings.morningBriefMinute
                ) { h, m in
                    app.settings.morningBriefHour = h
                    app.settings.morningBriefMinute = m
                    app.applySmartReminders()
                }
            }
        }
        .glacierCard()
    }

    private func reminderTimePresetRow(
        label: String,
        presets: [Int],
        selectedHour: Int,
        selectedMinute: Int,
        onSelect: @escaping (Int, Int) -> Void
    ) -> some View {
        HStack(spacing: 8) {
            Text(label).font(.system(size: 11.5)).foregroundColor(.secondary)
            Spacer()
            ForEach(presets, id: \.self) { totalMin in
                let h = totalMin / 60
                let m = totalMin % 60
                let selected = (selectedHour == h && selectedMinute == m)
                Button(String(format: "%02d:%02d", h, m)) {
                    onSelect(h, m)
                }
                .font(.system(size: 11, weight: .bold, design: .rounded))
                .foregroundColor(selected ? .white : GlacierTheme.deepBlue)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Capsule().fill(selected ? GlacierTheme.accentBlue : GlacierTheme.accentBlue.opacity(0.12)))
                .buttonStyle(.plain)
            }
        }
    }

    private var nfcTransitCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("NFC 交通卡保活 · 充值共存模式", systemImage: "creditcard.and.123")
                    .font(.system(size: 13.5, weight: .bold))
                    .foregroundColor(GlacierTheme.appleIndigo)
                Spacer()
                Text("严禁解绑")
                    .font(.system(size: 10.5, weight: .bold))
                    .foregroundColor(.orange)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(Color.orange.opacity(0.14)))
            }
            Text("交通卡离线存于手表 eSE 芯片，平时无需开小米运动健康也能直接刷闸机。需要充值或开新卡时，点下方按钮临时释放蓝牙，去官方 App 充完划掉后台即可一键切回。")
                .font(.system(size: 11))
                .foregroundColor(.secondary)
            HStack(spacing: 8) {
                Button {
                    app.ble.disconnect()
                    app.showToast("已释放蓝牙通道，现在可打开小米运动健康充值交通卡", icon: "creditcard.fill")
                } label: {
                    Text("临时释放蓝牙去充值")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundColor(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(GlacierTheme.appleIndigo))
                }
                .buttonStyle(.plain)

                Button {
                    _ = app.ble.retrieveSystemConnectedWatches()
                    app.showPairingSheet = true
                } label: {
                    Text("充完重连")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundColor(GlacierTheme.deepBlue)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(GlacierTheme.accentBlue.opacity(0.14)))
                }
                .buttonStyle(.plain)
            }
        }
        .glacierCard()
    }

    fileprivate static func alarmUnsupportedNoticeText(firmwareVersion: String?) -> String {
        if let raw = firmwareVersion {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                let version = (trimmed.hasPrefix("v") || trimmed.hasPrefix("V")) ? trimmed : "v\(trimmed)"
                return "手表固件 \(version) 未开放蓝牙闹钟同步接口，请直接在手表「闹钟」应用内增改，避免本地与表端不一致。"
            }
        }
        return "当前手表固件未响应蓝牙闹钟同步指令，请直接在手表「闹钟」应用内增改，避免本地与表端不一致。"
    }

    private var alarmsCard: some View {
        let isUnsupported = app.isAlarmBLESyncUnsupportedOnFirmware
        let isPending = app.isAlarmMutationPending
        let isControlsDisabled = isUnsupported || isPending

        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(isUnsupported ? "手表闹钟（表端本地）" : "手表闹钟（双向同步）")
                    .font(.system(size: 13.5, weight: .bold))
                Spacer()
                Button {
                    app.refreshAlarmsFromWatch()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundColor(GlacierTheme.deepBlue)
                        .padding(6)
                        .background(Circle().fill(GlacierTheme.accentBlue.opacity(0.14)))
                }
                .buttonStyle(.plain)
                .disabled(isControlsDisabled)
                .opacity(isControlsDisabled ? 0.45 : 1.0)
                .accessibilityLabel("刷新真表闹钟")

                Button("+ 添加闹钟") {
                    alarmEditorMode = .add
                }
                .font(.system(size: 11.5, weight: .bold))
                .foregroundColor(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Capsule().fill(GlacierTheme.accentBlue))
                .buttonStyle(.plain)
                .disabled(isControlsDisabled)
                .opacity(isControlsDisabled ? 0.45 : 1.0)
            }

            if isUnsupported {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "info.circle")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundColor(.orange)
                        .padding(.top, 1)
                    Text(Self.alarmUnsupportedNoticeText(firmwareVersion: app.ble.hardwareInfo.firmwareVersion))
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(GlacierTheme.recessedFill(scheme))
                )
            } else if !app.ble.connectionPhase.isEncryptedReady {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.circle")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundColor(.orange)
                    Text("未连接手表加密通道，请先连接手表后再增改闹钟")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(GlacierTheme.recessedFill(scheme))
                )
            }

            if isPending {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.mini)
                    Text("正在同步闹钟指令，等待手表确认…")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(GlacierTheme.recessedFill(scheme))
                )
            }

            if app.alarms.isEmpty {
                if isUnsupported {
                    Text("手表闹钟仅保存于表端本地，请在手表「闹钟」应用内查看与设置。")
                        .font(.system(size: 11.5))
                        .foregroundColor(.secondary)
                } else {
                    Text("手表当前暂无已同步闹钟，连接支持蓝牙闹钟同步的固件后可点右上角「+ 添加闹钟」写入并等待手表确认。")
                        .font(.system(size: 11.5))
                        .foregroundColor(.secondary)
                }
            }

            ForEach(app.alarms) { alarm in
                let subtitle = Self.alarmSubtitle(for: alarm)
                HStack(spacing: 10) {
                    Button {
                        alarmEditorMode = .edit(alarm)
                    } label: {
                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(alarm.formattedTime)
                                    .font(.system(size: 20, weight: .bold, design: .rounded))
                                    .monospacedDigit()
                                    .foregroundColor(alarm.isEnabled ? .primary : .secondary)
                                HStack(spacing: 4) {
                                    Text(subtitle)
                                        .font(.system(size: 11.5))
                                        .foregroundColor(.secondary)
                                        .lineLimit(1)
                                    if !isUnsupported {
                                        Image(systemName: "pencil")
                                            .font(.system(size: 9.5, weight: .semibold))
                                            .foregroundColor(.secondary.opacity(0.65))
                                    }
                                }
                            }
                            Spacer(minLength: 4)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(isControlsDisabled)
                    .opacity(isControlsDisabled ? 0.65 : 1.0)
                    .accessibilityLabel("编辑闹钟 \(alarm.formattedTime)，\(subtitle)")

                    Toggle("", isOn: Binding(
                        get: { alarm.isEnabled },
                        set: { newValue in
                            if newValue != alarm.isEnabled {
                                app.toggleAlarm(alarm)
                            }
                        }
                    ))
                    .labelsHidden()
                    .tint(GlacierTheme.accentBlue)
                    .disabled(isControlsDisabled)

                    Button {
                        app.deleteAlarm(alarm)
                    } label: {
                        Image(systemName: "trash")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                            .frame(minWidth: 36, minHeight: 36)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(isControlsDisabled)
                    .opacity(isControlsDisabled ? 0.45 : 1.0)
                    .accessibilityLabel("删除闹钟 \(alarm.formattedTime)")
                }
                if alarm.id != app.alarms.last?.id { Divider() }
            }
        }
        .glacierCard()
    }

    fileprivate static func cleanedCustomLabel(for alarm: WatchAlarm) -> String {
        let trimmed = alarm.label.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return ""
        }
        let summary = alarm.repeatSummaryText
        if trimmed == summary {
            return ""
        }
        let mask = alarm.repeatMask & 0x7F
        if trimmed == "自定义" && mask != 0x7F && mask != 0b0011111 {
            return ""
        }
        return trimmed
    }

    private static func alarmSubtitle(for alarm: WatchAlarm) -> String {
        let summary = alarm.repeatSummaryText
        let customLabel = cleanedCustomLabel(for: alarm)
        if customLabel.isEmpty {
            return summary
        }
        return "\(summary) · \(customLabel)"
    }

    private var sensorsAndProfileCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("身体机能传感器与体能档案").font(.system(size: 13.5, weight: .bold))

            monitorToggleRow(
                title: "全天压力 & 夜间 HRV 监测",
                subtitle: "压力持续高于 80 提醒呼吸引导 · bleapi_fitness_pressure",
                isOn: Binding(get: { app.settings.allDayStressAndHRVEnabled }, set: { app.settings.allDayStressAndHRVEnabled = $0; app.syncHealthMonitors() })
            )
            Divider()
            monitorToggleRow(
                title: "全天心率 & 高心率预警 (\(app.settings.highHeartRateAlertBPM) bpm)",
                subtitle: "静息持续超阈值震动提醒",
                isOn: Binding(get: { app.settings.continuousHREnabled }, set: { app.settings.continuousHREnabled = $0; app.syncHealthMonitors() })
            )
            Divider()
            monitorToggleRow(
                title: "夜间血氧 SpO2 监测",
                subtitle: "辅助睡眠呼吸与血氧评估 · bleapi_fitness_set_bood_oxygen",
                isOn: Binding(get: { app.settings.nightSpO2Enabled }, set: { app.settings.nightSpO2Enabled = $0; app.syncHealthMonitors() })
            )
            Divider()
            monitorToggleRow(
                title: "有效站立与久坐提醒",
                subtitle: "每小时站立 1 分钟达成活力三环",
                isOn: Binding(get: { app.settings.sedentaryReminderEnabled }, set: { app.settings.sedentaryReminderEnabled = $0; app.syncHealthMonitors() })
            )
            Divider()
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("体能档案（\(app.settings.bodyProfile.heightCm)cm · \(String(format: "%.0f", app.settings.bodyProfile.weightKg))kg · 预警 \(app.settings.highHeartRateAlertBPM)）")
                        .font(.system(size: 13, weight: .semibold))
                    Text("轻点编辑并下发手表校准 VO2max 与热量消耗").font(.system(size: 10.5)).foregroundColor(.secondary)
                }
                Spacer()
                Button("编辑档案") { showBodyProfileSheet = true }
                    .font(.system(size: 11.5, weight: .bold))
                    .foregroundColor(GlacierTheme.deepBlue)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 6)
                    .background(Capsule().fill(GlacierTheme.accentBlue.opacity(0.14)))
            }
            Divider()
            HStack {
                Text("外观主题").font(.system(size: 13, weight: .semibold))
                Spacer()
                Picker("外观", selection: Binding(
                    get: { app.forceDarkMode == nil ? 0 : (app.forceDarkMode == false ? 1 : 2) },
                    set: { val in app.forceDarkMode = val == 0 ? nil : (val == 2) }
                )) {
                    Text("自动").tag(0)
                    Text("冰川").tag(1)
                    Text("深色").tag(2)
                }
                .pickerStyle(.segmented)
                .frame(width: 146)
            }
        }
        .glacierCard()
    }

    private func presetPill(_ title: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .font(.system(size: 11, weight: .semibold))
            .foregroundColor(.primary)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Capsule().fill(Color.secondary.opacity(0.10)))
    }

    private func monitorToggleRow(title: String, subtitle: String, isOn: Binding<Bool>) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13, weight: .semibold))
                Text(subtitle).font(.system(size: 10.5)).foregroundColor(.secondary)
            }
            Spacer()
            Toggle("", isOn: isOn)
                .labelsHidden()
                .tint(GlacierTheme.accentBlue)
        }
    }
}

private enum AlarmEditorMode: Identifiable {
    case add
    case edit(WatchAlarm)

    var id: String {
        switch self {
        case .add:
            return "add"
        case .edit(let alarm):
            return "edit-\(alarm.id.uuidString)"
        }
    }
}

private struct AlarmEditorSheet: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var app: AppState

    let mode: AlarmEditorMode

    @State private var alarmDate: Date
    @State private var newAlarmLabel: String
    @State private var repeatMask: UInt8

    private struct RepeatPreset: Identifiable {
        let title: String
        let mask: UInt8

        var id: UInt8 { mask }
    }

    private static let repeatPresets: [RepeatPreset] = [
        RepeatPreset(title: "每天", mask: 0x7F),
        RepeatPreset(title: "工作日", mask: 0b0011111),
        RepeatPreset(title: "周末", mask: 0b1100000),
        RepeatPreset(title: "仅一次", mask: 0)
    ]

    init(mode: AlarmEditorMode) {
        self.mode = mode
        switch mode {
        case .add:
            let defaultDate = Calendar.current.date(bySettingHour: 7, minute: 30, second: 0, of: Date()) ?? Date()
            _alarmDate = State(initialValue: defaultDate)
            _newAlarmLabel = State(initialValue: "")
            _repeatMask = State(initialValue: 0x7F)
        case .edit(let alarm):
            let safeHour = max(0, min(23, alarm.hour))
            let safeMinute = max(0, min(59, alarm.minute))
            let existingDate = Calendar.current.date(bySettingHour: safeHour, minute: safeMinute, second: 0, of: Date()) ?? Date()
            _alarmDate = State(initialValue: existingDate)
            _newAlarmLabel = State(initialValue: ControlWatchfaceTabView.cleanedCustomLabel(for: alarm))
            _repeatMask = State(initialValue: alarm.repeatMask & 0x7F)
        }
    }

    private var isEditing: Bool {
        if case .edit = mode {
            return true
        }
        return false
    }

    private var navigationTitleText: String {
        isEditing ? "编辑手表闹钟" : "添加手表闹钟"
    }

    private var confirmButtonTitle: String {
        isEditing ? "保存修改" : "写入手表"
    }

    private var unselectedPillFill: Color {
        scheme == .dark ? Color.white.opacity(0.11) : GlacierTheme.recessedFill(scheme)
    }

    private var isSubmitDisabled: Bool {
        !app.ble.connectionPhase.isEncryptedReady
            || app.isAlarmBLESyncUnsupportedOnFirmware
            || app.isAlarmMutationPending
    }

    var body: some View {
        NavigationStack {
            Form {
                if app.isAlarmBLESyncUnsupportedOnFirmware {
                    Section {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "info.circle")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundColor(.orange)
                                .padding(.top, 1)
                            Text(ControlWatchfaceTabView.alarmUnsupportedNoticeText(firmwareVersion: app.ble.hardwareInfo.firmwareVersion))
                                .font(.system(size: 12))
                                .foregroundColor(.secondary)
                        }
                    }
                } else if !app.ble.connectionPhase.isEncryptedReady {
                    Section {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.circle")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundColor(.orange)
                            Text("未连接手表加密通道，请先连接手表后再增改闹钟")
                                .font(.system(size: 12))
                                .foregroundColor(.secondary)
                        }
                    }
                }

                if app.isAlarmMutationPending {
                    Section {
                        HStack(spacing: 8) {
                            ProgressView()
                                .controlSize(.mini)
                            Text("正在同步闹钟指令，等待手表确认…")
                                .font(.system(size: 12))
                                .foregroundColor(.secondary)
                        }
                    }
                }

                Section(header: Text("闹钟时间")) {
                    DatePicker("闹钟时间", selection: $alarmDate, displayedComponents: .hourAndMinute)
                        .datePickerStyle(.wheel)
                        .labelsHidden()
                        .frame(maxWidth: .infinity, alignment: .center)
                }

                Section(header:
                    HStack {
                        Text("重复周期")
                        Spacer()
                        Text(WatchAlarm.repeatSummary(for: repeatMask))
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(GlacierTheme.accentBlue)
                    }
                    .textCase(nil)
                ) {
                    HStack(spacing: 8) {
                        ForEach(Self.repeatPresets) { preset in
                            let selected = (repeatMask & 0x7F) == preset.mask
                            Button {
                                repeatMask = preset.mask
                            } label: {
                                Text(preset.title)
                                    .font(.system(size: 12.5, weight: .semibold))
                                    .foregroundColor(selected ? .white : .primary)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 8)
                                    .background(
                                        Capsule()
                                            .fill(selected ? GlacierTheme.accentBlue : unselectedPillFill)
                                    )
                                    .contentShape(Capsule())
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(selected ? AccessibilityTraits.isSelected : AccessibilityTraits())
                        }
                    }
                    .padding(.vertical, 2)

                    HStack(spacing: 4) {
                        ForEach(WatchAlarm.weekdayBitSpecs) { spec in
                            let bitMask = UInt8(1 << spec.bit)
                            let selected = (repeatMask & bitMask) != 0
                            Button {
                                toggleWeekdayBit(spec.bit)
                            } label: {
                                Text(spec.shortName)
                                    .font(.system(size: 13, weight: .bold))
                                    .foregroundColor(selected ? .white : .primary)
                                    .frame(width: 34, height: 34)
                                    .background(
                                        Circle()
                                            .fill(selected ? GlacierTheme.accentBlue : unselectedPillFill)
                                    )
                                    .frame(maxWidth: .infinity)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(spec.fullName)
                            .accessibilityAddTraits(selected ? AccessibilityTraits.isSelected : AccessibilityTraits())
                        }
                    }
                    .padding(.vertical, 4)
                }

                Section(header: Text("备注标签")) {
                    HStack(spacing: 8) {
                        TextField("备注标签（可选，例如：起床）", text: $newAlarmLabel)
                        if !newAlarmLabel.isEmpty {
                            Button {
                                newAlarmLabel = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 15))
                                    .foregroundColor(.secondary.opacity(0.7))
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("清空备注标签")
                        }
                    }
                }
            }
            .navigationTitle(navigationTitleText)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(confirmButtonTitle) {
                        commitAlarm()
                    }
                    .font(.system(size: 15, weight: .semibold))
                    .disabled(isSubmitDisabled)
                }
            }
        }
    }

    private func toggleWeekdayBit(_ bit: Int) {
        let bitMask = UInt8(1 << bit)
        if (repeatMask & bitMask) != 0 {
            repeatMask = (repeatMask & ~bitMask) & 0x7F
        } else {
            repeatMask = (repeatMask | bitMask) & 0x7F
        }
    }

    private func commitAlarm() {
        guard !isSubmitDisabled else { return }
        let comps = Calendar.current.dateComponents([.hour, .minute], from: alarmDate)
        let hour = comps.hour ?? 7
        let minute = comps.minute ?? 30
        let trimmedLabel = newAlarmLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedMask = repeatMask & 0x7F

        switch mode {
        case .add:
            app.addAlarm(
                hour: hour,
                minute: minute,
                label: trimmedLabel,
                repeatMask: normalizedMask
            )
        case .edit(let existing):
            let latest = app.alarms.first(where: { $0.id == existing.id })
                ?? (existing.firmwareIndex > 0 ? app.alarms.first(where: { $0.firmwareIndex == existing.firmwareIndex }) : nil)
                ?? existing
            var updated = latest
            updated.hour = hour
            updated.minute = minute
            updated.label = trimmedLabel
            updated.repeatMask = normalizedMask
            app.updateAlarm(updated)
        }
        dismiss()
    }
}
