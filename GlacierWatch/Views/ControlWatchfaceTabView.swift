import SwiftUI

struct ControlWatchfaceTabView: View {
    @Environment(\.colorScheme) private var scheme
    @EnvironmentObject private var app: AppState

    @State private var newKeywordInput: String = ""
    @State private var smsTestSample: String = "【某商城】限时特惠满300减80优惠券已到账，拒收请回T退订"
    @State private var showAddAlarmSheet: Bool = false
    @State private var newAlarmDate: Date = Calendar.current.date(bySettingHour: 7, minute: 30, second: 0, of: Date()) ?? Date()
    @State private var newAlarmLabel: String = "每天"

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(spacing: 13) {
                // Header
                HStack {
                    Text("过滤与手表控制")
                        .font(.system(size: 20, weight: .heavy, design: .rounded))
                    Spacer()
                    Button("配对 / 密钥") { app.showPairingSheet = true }
                        .font(.system(size: 11.5, weight: .bold))
                        .foregroundColor(GlacierTheme.deepBlue)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Capsule().fill(GlacierTheme.accentBlue.opacity(0.14)))
                }

                // 1. ANCS App Message Whitelist (Real K65 Bundle IDs!)
                appMessageFilterCard

                // 2. iOS Native SMS Spam Filter (ILMessageFilterExtension + Live Tester!)
                smsFilterCard

                // 3. Watchface Switcher
                watchfaceCard

                // 4. Open-Meteo Sky-Blue Weather Push Card
                weatherPushCard

                // 5. Side Button & iPhone Calendar Sync
                sideButtonAndCalendarCard

                // 5.5. NFC Transit Card Coexistence (Release BLE temporarily for recharge)
                nfcTransitCard

                // 6. Watch Alarms
                alarmsCard

                // 7. Body Vitals Sensors, High-HR Alert, Profile & Appearance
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

                Spacer(minLength: 96)
            }
            .padding(.horizontal, 17)
            .padding(.top, 8)
        }
        .sheet(isPresented: $showAddAlarmSheet) {
            NavigationView {
                Form {
                    DatePicker("闹钟时间", selection: $newAlarmDate, displayedComponents: .hourAndMinute)
                        .datePickerStyle(.wheel)
                    TextField("备注标签（例如：工作日）", text: $newAlarmLabel)
                }
                .navigationTitle("添加手表闹钟")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("取消") { showAddAlarmSheet = false } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("下发") {
                            let comps = Calendar.current.dateComponents([.hour, .minute], from: newAlarmDate)
                            app.addAlarm(hour: comps.hour ?? 7, minute: comps.minute ?? 30, label: newAlarmLabel)
                            showAddAlarmSheet = false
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
                    }
                    .font(.system(size: 10.5, weight: .semibold))
                    Button("测验证码") {
                        smsTestSample = "【顺丰速运】您的取件验证码为 482910，5分钟内有效。"
                    }
                    .font(.system(size: 10.5, weight: .semibold))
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
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("已安装表盘（实时联动）").font(.system(size: 13.5, weight: .bold))
                Spacer()
                Text(app.selectedWatchFace.displayName).font(.system(size: 11.5)).foregroundColor(.secondary)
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
                                sleepDurationText: app.activeSleepNight.compactDuration
                            )
                            .frame(width: 54, height: 68)
                            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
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

    private var weatherPushCard: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Open-Meteo 自动天气 · 免 API Key").font(.system(size: 11, weight: .semibold)).opacity(0.80)
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("\(Int(app.weather.currentWeather.temperatureC.rounded()))°").font(.system(size: 27, weight: .heavy, design: .rounded))
                    Text("\(app.weather.currentWeather.conditionText) · \(Int(app.weather.currentWeather.minTempC.rounded()))°/\(Int(app.weather.currentWeather.maxTempC.rounded()))°")
                        .font(.system(size: 13.5, weight: .bold))
                }
                Text("\(app.weather.currentWeather.cityName) · 气压 \(Int(app.weather.currentWeather.pressureHPa.rounded())) hPa")
                    .font(.system(size: 10.5)).opacity(0.82)
            }
            Spacer()
            Button { app.refreshAndPushWeather() } label: {
                Text(app.weather.isFetching ? "拉取中…" : "立即推表")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundColor(GlacierTheme.deepBlue)
                    .fixedSize()
                    .padding(.horizontal, 13)
                    .padding(.vertical, 8)
                    .background(Capsule().fill(Color.white.opacity(0.95)))
            }
            .disabled(app.weather.isFetching)
        }
        .foregroundColor(GlacierTheme.skyCardTextColor(scheme))
        .skyGlassCard(cornerRadius: 24, padding: 15)
    }

    private var sideButtonAndCalendarCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("手表侧键快捷启动（实证接口）").font(.system(size: 13.5, weight: .bold))
                Spacer()
                Text(app.settings.sideButtonShortcut.rawValue).font(.system(size: 11)).foregroundColor(.secondary)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(SideButtonShortcut.allCases) { item in
                        let active = app.settings.sideButtonShortcut == item
                        Button(item.rawValue) { app.selectSideButton(item) }
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundColor(active ? .white : .primary)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 6)
                            .background(Capsule().fill(active ? GlacierTheme.accentBlue : Color.secondary.opacity(0.12)))
                    }
                }
            }
            Divider()
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("同步 iPhone 日历日程").font(.system(size: 13, weight: .semibold))
                    Text("推送未来 3 天日程提醒 · bleapi_calendar").font(.system(size: 10.5)).foregroundColor(.secondary)
                }
                Spacer()
                Button("立即同步") { app.syncCalendarToWatch() }
                    .font(.system(size: 11.5, weight: .bold))
                    .foregroundColor(GlacierTheme.deepBlue)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 6)
                    .background(Capsule().fill(GlacierTheme.accentBlue.opacity(0.14)))
            }
        }
        .glacierCard()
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

    private var alarmsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("手表闹钟").font(.system(size: 13.5, weight: .bold))
                Spacer()
                Button("+ 添加闹钟") { showAddAlarmSheet = true }
                    .font(.system(size: 11.5, weight: .bold))
                    .foregroundColor(GlacierTheme.deepBlue)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(GlacierTheme.accentBlue.opacity(0.14)))
            }
            ForEach(app.alarms) { alarm in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(alarm.formattedTime).font(.system(size: 20, weight: .bold, design: .rounded))
                        Text(alarm.label).font(.system(size: 11)).foregroundColor(.secondary)
                    }
                    Spacer()
                    Toggle("", isOn: Binding(get: { alarm.isEnabled }, set: { _ in app.toggleAlarm(alarm) }))
                        .labelsHidden()
                        .tint(GlacierTheme.accentBlue)
                }
                if alarm.id != app.alarms.last?.id { Divider() }
            }
        }
        .glacierCard()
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
                    Text("体能档案（\(app.settings.bodyProfile.heightCm)cm · \(String(format: "%.0f", app.settings.bodyProfile.weightKg))kg）")
                        .font(.system(size: 13, weight: .semibold))
                    Text("下发手表校准 VO2max 与热量消耗").font(.system(size: 10.5)).foregroundColor(.secondary)
                }
                Spacer()
                Button("同步档案") { app.syncUserBodyProfile() }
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
