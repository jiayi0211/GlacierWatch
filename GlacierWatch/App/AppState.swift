import Foundation
import SwiftUI
import Combine
import UIKit

@MainActor
final class AppState: ObservableObject {
    @Published var selectedTab: MainTab = .overview
    @Published var selectedHealthSubTab: HealthSubTab = .sleep
    @Published var selectedControlSubTab: ControlSubTab = .commute

    @Published var selectedWatchFace: WatchFaceStyle = .glacier { didSet { persistWatchFace() } }
    @Published var settings: WatchSettings = WatchSettings() { didSet { persistSettings() } }
    @Published var alarms: [WatchAlarm] = [
        WatchAlarm(firmwareIndex: 1, hour: 7, minute: 0, label: "工作日", isEnabled: true),
        WatchAlarm(firmwareIndex: 2, hour: 8, minute: 30, label: "周末", isEnabled: false)
    ] { didSet { persistAlarms() } }

    @Published var appNotificationRules: [NotificationAppRule] = NotificationAppRule.k65DefaultRules {
        didSet { persistAppRules() }
    }
    @Published var smsFilterRules: SMSFilterRules = SMSFilterRules.loadShared() {
        didSet { smsFilterRules.saveShared() }
    }

    @Published var stageMapping: SleepStageEnumMapping = SleepStageEnumMapping() { didSet { persistStageMapping() } }
    @Published var sleepNights: [SleepNightSummary] = SleepNightSummary.sampleNights()
    @Published var dailySnapshot: DailyHealthSnapshot = .sample

    @Published var isSyncingBLE: Bool = false
    @Published var isSyncingHealthKit: Bool = false
    @Published var isReadingHealthKit: Bool = false
    @Published var healthDataSource: HealthDataSource = .demoPreview
    @Published var lastSyncText: String = "等待读取 Apple 健康或连接手表"
    @Published var logs: [BLELogEntry] = []

    var hasLiveWatchHealthData: Bool {
        healthDataSource == .watchBLELive
    }

    @Published var showPairingSheet: Bool = false
    @Published var showBreathingSheet: Bool = false
    @Published var showLabSheet: Bool = false
    @Published var showTransitSheet: Bool = false
    @Published var showDemoHealthWriteAlert: Bool = false
    @Published var toastMessage: String?
    @Published var toastIcon: String = "checkmark.circle.fill"
    @Published var forceDarkMode: Bool? = nil { didSet { persistAppearance() } }

    let ble = WatchBLEManager()
    let healthKit = HealthKitManager()
    let weather = WeatherService()
    let calendar = CalendarSyncService()
    let notifications = LocalNotificationService()
    let transit = TransitCommuteService()
    let navigation = TurnByTurnNavigationService()

    var hasActiveTripOverlay: Bool {
        navigation.activeNav != nil || transit.activeRide != nil
    }

    private var cancellables = Set<AnyCancellable>()
    private var toastDismissTask: Task<Void, Never>?

    private enum DefaultsKey {
        static let watchFace = "glacierwatch.watchface"
        static let settings = "glacierwatch.settings"
        static let alarms = "glacierwatch.alarms"
        static let appRules = "glacierwatch.appRules"
        static let stageMapping = "glacierwatch.stageMapping"
        static let appearance = "glacierwatch.appearance"
    }

    init() {
        loadPersistedState()

        ble.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)
        healthKit.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)
        weather.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)
        calendar.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)
        notifications.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)
        transit.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)
        navigation.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)

        transit.bindNotificationService(notifications)
        navigation.bindNotificationService(notifications)
        navigation.onNavEvent = { [weak self] msg in
            Task { @MainActor in
                self?.appendLog(.info, msg)
            }
        }
        transit.onArrivalTriggered = { [weak self] destination, dist in
            Task { @MainActor in
                guard let self else { return }
                self.haptic(.heavy)
                let msg = dist != nil ? "已接近「\(destination)」(\(dist!)m)，准备下车刷表内交通卡！" : "「\(destination)」到站提醒触发，请准备下车！"
                self.appendLog(.info, "坐车到站提醒：\(msg)")
                self.showToast(msg, icon: "tram.fill")
            }
        }

        ble.onUnexpectedDisconnect = { [weak self] name in
            Task { @MainActor in
                guard let self, self.settings.disconnectAlertEnabled else { return }
                self.notifications.fireWatchDisconnectAlert(deviceName: name)
            }
        }

        ble.onLog = { [weak self] dir, msg in
            Task { @MainActor in self?.appendLog(dir, msg) }
        }

        appendLog(.info, "GlacierWatch 启动 · midr.watch.k65 (v1.2.253)")
        appendLog(.info, "已加载 12 条固件实证 ANCS iOS Bundle ID 过滤规则与本地短信过滤规则")
        appendLog(.info, "HealthKit 11 项体能指标就绪（睡眠四分期/呼吸/心率/静息/血氧/HRV/VO2max/正念）")
    }

    var activeSleepNight: SleepNightSummary {
        sleepNights.first ?? SleepNightSummary.sampleNights()[0]
    }

    var bodyBattery: BodyBatterySummary {
        WellnessAnalyticsEngine.computeBodyBattery(night: activeSleepNight, snapshot: dailySnapshot)
    }

    var recoveryStrain: RecoveryStrainSummary {
        WellnessAnalyticsEngine.computeRecoveryStrain(night: activeSleepNight, snapshot: dailySnapshot)
    }

    var trainingLoad: TrainingLoadSummary {
        WellnessAnalyticsEngine.computeTrainingLoad(night: activeSleepNight, snapshot: dailySnapshot)
    }

    var anomalyRadar: AnomalyRadarSummary {
        WellnessAnalyticsEngine.computeAnomalyRadar(night: activeSleepNight, snapshot: dailySnapshot)
    }

    var allowedAppCount: Int {
        appNotificationRules.filter(\.isAllowed).count
    }

    func appendLog(_ direction: BLELogEntry.Direction, _ message: String) {
        logs.insert(BLELogEntry(timestamp: Date(), direction: direction, message: message), at: 0)
        if logs.count > 120 { logs.removeLast(logs.count - 120) }
    }

    func showToast(_ message: String, icon: String = "checkmark.circle.fill") {
        toastMessage = message
        toastIcon = icon
        toastDismissTask?.cancel()
        toastDismissTask = Task {
            try? await Task.sleep(nanoseconds: 2_300_000_000)
            if !Task.isCancelled {
                withAnimation(.easeOut(duration: 0.25)) { self.toastMessage = nil }
            }
        }
    }

    func haptic(_ style: UIImpactFeedbackGenerator.FeedbackStyle = .light) {
        UIImpactFeedbackGenerator(style: style).impactOccurred()
    }

    // MARK: - Navigation Shortcuts

    func jumpToHealth(_ subTab: HealthSubTab) {
        haptic(.light)
        selectedHealthSubTab = subTab
        withAnimation(.easeInOut(duration: 0.2)) {
            selectedTab = .health
        }
    }

    // MARK: - Watch Actions

    func performFullSync() {
        Task { await performFullSyncAsync() }
    }

    /// 供原生 SwiftUI `.refreshable` 下拉刷新与工具栏同步按钮调用
    func performFullSyncAsync() async {
        guard !isSyncingBLE else { return }
        haptic(.medium)
        isSyncingBLE = true
        defer { isSyncingBLE = false }

        if ble.connectionPhase.isLiveConnected {
            ble.sendCommand(XiaomiWearProtocol.buildDeviceStatusQuery())
            ble.sendCommand(XiaomiWearProtocol.buildFitnessSyncRequest())
        }

        #if !FREE_SIGN_NO_HEALTHKIT
        if healthKit.isAuthorized || healthDataSource == .appleHealthHistory {
            await refreshFromAppleHealth(silent: true)
        }
        #endif

        try? await Task.sleep(nanoseconds: 450_000_000)
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm"
        let sourceLabel = ble.connectionPhase.isLiveConnected
            ? "蓝牙直连"
            : (healthDataSource == .appleHealthHistory ? "Apple 健康实测" : "预览模式")
        lastSyncText = "更新于 \(fmt.string(from: Date())) · \(sourceLabel)"
        showToast(
            ble.connectionPhase.isLiveConnected
                ? "已向手表下发同步并刷新本地健康指标"
                : (healthDataSource == .appleHealthHistory ? "已从 Apple 健康刷新真实身体电量与负荷" : "同步完成（点「读健康」可加载你的真实数据）"),
            icon: "arrow.triangle.2.circlepath.circle.fill"
        )
    }

    func selectWatchFace(_ style: WatchFaceStyle) {
        haptic(.light)
        selectedWatchFace = style
        ble.sendCommand(XiaomiWearProtocol.buildSetWatchFace(style))
        showToast("已切换表盘：\(style.displayName)", icon: "applewatch")
    }

    func cycleWatchFace() {
        let all = WatchFaceStyle.allCases
        guard let idx = all.firstIndex(of: selectedWatchFace) else { return }
        selectWatchFace(all[(idx + 1) % all.count])
    }

    func triggerFindWatch() {
        haptic(.medium)
        ble.sendCommand(XiaomiWearProtocol.buildFindWatch(ring: true))
        showToast("已发送找手表响铃震动指令", icon: "bell.and.waves.left.and.right.fill")
    }

    func triggerRemoteCamera() {
        haptic(.light)
        ble.sendCommand(XiaomiWearProtocol.buildRemoteCameraTrigger())
        showToast("表端遥控拍照快门已就绪", icon: "camera.fill")
    }

    func toggleDND() {
        haptic(.light)
        settings.dndEnabled.toggle()
        ble.sendCommand(XiaomiWearProtocol.buildQuietMode(enabled: settings.dndEnabled))
        showToast(settings.dndEnabled ? "手表勿扰已开启" : "手表勿扰已关闭", icon: "moon.fill")
    }

    func toggleWristRaise() {
        haptic(.light)
        settings.wristRaiseEnabled.toggle()
        ble.sendCommand(XiaomiWearProtocol.buildWristScreen(enabled: settings.wristRaiseEnabled))
        showToast(settings.wristRaiseEnabled ? "抬腕亮屏已开启" : "抬腕亮屏已关闭", icon: "hand.raised.fill")
    }

    func selectSideButton(_ shortcut: SideButtonShortcut) {
        haptic(.light)
        settings.sideButtonShortcut = shortcut
        ble.sendCommand(XiaomiWearProtocol.buildSideButtonShortcut(shortcut))
        showToast("侧键快捷功能已设为：\(shortcut.rawValue)", icon: "button.programmable")
    }

    func syncHealthMonitors() {
        haptic(.light)
        ble.sendCommand(XiaomiWearProtocol.buildHealthMonitorSync(settings: settings))
        showToast("传感器监测与预警配置已下发", icon: "waveform.path.ecg")
    }

    func syncUserBodyProfile() {
        haptic(.light)
        ble.sendCommand(XiaomiWearProtocol.buildUserProfileSync(settings.bodyProfile))
        showToast("体能档案已下发手表（用于校准 VO2max）", icon: "figure.run")
    }

    func syncCalendarToWatch() {
        haptic(.light)
        Task {
            appendLog(.info, "正在读取 iPhone 系统日历未来 3 天日程（EventKit）…")
            let events = await calendar.requestAccessAndFetchUpcoming(daysAhead: 3)
            guard calendar.isAuthorized else {
                showToast("请在系统设置授予 GlacierWatch 日历读取权限", icon: "exclamationmark.triangle.fill")
                return
            }
            ble.sendCommand(XiaomiWearProtocol.buildCalendarSync(events: events))
            if events.isEmpty {
                showToast("未来 3 天暂无日历日程", icon: "calendar")
            } else {
                showToast("已读取并推送 \(events.count) 条近期日历日程", icon: "calendar.badge.checkmark")
            }
        }
    }

    // MARK: - Smart Local Reminders & Transit Arrival Guard

    func applySmartReminders() {
        haptic(.light)
        Task {
            if settings.bedtimeReminderEnabled || settings.morningBriefEnabled || settings.disconnectAlertEnabled {
                _ = await notifications.requestAuthorization()
            }
            notifications.scheduleDailyBedtimeReminder(
                enabled: settings.bedtimeReminderEnabled,
                hour: settings.bedtimeReminderHour,
                minute: settings.bedtimeReminderMinute
            )
            notifications.scheduleMorningBriefing(
                enabled: settings.morningBriefEnabled,
                hour: settings.morningBriefHour,
                minute: settings.morningBriefMinute,
                bodyBattery: bodyBattery.currentLevel,
                recoveryText: recoveryStrain.zone.rawValue
            )
            showToast("智能本地提醒已更新（手表同步震动）", icon: "bell.badge.fill")
        }
    }

    func triggerTestANCSWatchNotification() {
        haptic(.medium)
        Task {
            let ok = await notifications.requestAuthorization()
            guard ok else {
                showToast("请先允许通知权限，手表才能经 ANCS 震动", icon: "exclamationmark.triangle.fill")
                return
            }
            notifications.sendTestANCSWatchNotification()
            showToast("3 秒后触发测试通知，留意手腕震动", icon: "applewatch.radiowaves.left.and.right")
        }
    }

    func startTransitCountdown(destination: String, lineHint: String, minutes: Int, leadMinutes: Int = 5) {
        haptic(.medium)
        Task {
            _ = await notifications.requestAuthorization()
            transit.startCountdownRide(destination: destination, lineHint: lineHint, minutes: minutes, leadMinutes: leadMinutes)
            appendLog(.info, "开启坐车防过站（倒计时）：目的地 \(destination)，预计 \(minutes) 分钟，提前 \(leadMinutes) 分钟预警")
            showToast("坐车提醒已开启：\(destination) · \(minutes) 分钟", icon: "tram.fill")
        }
    }

    func startTransitGeofence(stop: SavedTransitStop) {
        haptic(.medium)
        Task {
            _ = await notifications.requestAuthorization()
            transit.startGeofenceRide(stop: stop)
            let modeDesc = stop.hasCoordinate ? "地理围栏 \(Int(stop.radiusMeters))m" : "倒计时 \(stop.defaultMinutes) 分钟"
            appendLog(.info, "开启坐车防过站（\(modeDesc)）：\(stop.name)")
            showToast("坐车提醒已开启：\(stop.name)（\(modeDesc)）", icon: "location.circle.fill")
        }
    }

    func stopTransitRide() {
        haptic(.light)
        transit.stopActiveRide()
        showToast("本次坐车提醒已结束，祝出行顺利", icon: "checkmark.circle.fill")
    }

    func startTurnNavigation(to place: TransitSearchPlace, mode: NavTransportMode) {
        haptic(.medium)
        Task {
            _ = await notifications.requestAuthorization()
            navigation.startNavigation(to: place, mode: mode)
            showToast("锁屏导航已开始：前往「\(place.name)」，锁屏也会推表提示转向", icon: "arrow.triangle.turn.up.right.diamond.fill")
        }
    }

    func stopTurnNavigation() {
        haptic(.light)
        navigation.stopNavigation()
        showToast("已结束锁屏转向导航并关闭后台定位", icon: "flag.checkered")
    }

    func sendDemoTurnPromptToWatch() {
        haptic(.medium)
        Task {
            let ok = await notifications.requestAuthorization()
            guard ok else {
                showToast("请先允许通知权限，手表才能经 ANCS 显示左转/右转", icon: "exclamationmark.triangle.fill")
                return
            }
            navigation.sendDemoTurnToWatch()
            showToast("已推送模拟转向至手表，留意手腕震动", icon: "arrow.turn.up.right")
        }
    }

    // MARK: - Notification App & SMS Filtering

    func toggleAppNotification(_ rule: NotificationAppRule) {
        guard let idx = appNotificationRules.firstIndex(where: { $0.id == rule.id }) else { return }
        haptic(.light)
        appNotificationRules[idx].isAllowed.toggle()
        let updated = appNotificationRules[idx]
        ble.sendCommand(XiaomiWearProtocol.buildNotificationAppFilter(bundleID: updated.id, allowed: updated.isAllowed))
        showToast("\(updated.displayName) 消息已\(updated.isAllowed ? "放行" : "屏蔽")", icon: updated.isAllowed ? "bell.fill" : "bell.slash.fill")
    }

    func applyAppFilterPreset(_ mode: String) {
        haptic(.light)
        for idx in appNotificationRules.indices {
            switch mode {
            case "essential":
                appNotificationRules[idx].isAllowed = appNotificationRules[idx].isEssential
            case "noAds":
                appNotificationRules[idx].isAllowed = !appNotificationRules[idx].isMarketingHeavy
            default:
                appNotificationRules[idx].isAllowed = true
            }
            let r = appNotificationRules[idx]
            ble.sendCommand(XiaomiWearProtocol.buildNotificationAppFilter(bundleID: r.id, allowed: r.isAllowed))
        }
        showToast("已批量下发手表 ANCS 消息白名单", icon: "checkmark.shield.fill")
    }

    func addSMSBlockedKeyword(_ raw: String) {
        let word = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !word.isEmpty, !smsFilterRules.blockedKeywords.contains(word) else { return }
        haptic(.light)
        smsFilterRules.blockedKeywords.append(word)
        appendLog(.info, "ILMessageFilterExtension 屏蔽词已新增：\(word)")
        showToast("已添加短信屏蔽词：\(word)", icon: "hand.raised.slash.fill")
    }

    func removeSMSBlockedKeyword(_ word: String) {
        smsFilterRules.blockedKeywords.removeAll { $0 == word }
    }

    // MARK: - Alarms & Weather

    func toggleAlarm(_ alarm: WatchAlarm) {
        guard let idx = alarms.firstIndex(where: { $0.id == alarm.id }) else { return }
        haptic(.light)
        alarms[idx].isEnabled.toggle()
        ble.sendCommand(XiaomiWearProtocol.buildAlarmUpdate(alarms[idx]))
        showToast("闹钟 \(alarms[idx].formattedTime) \(alarms[idx].isEnabled ? "已开启" : "已关闭")", icon: "alarm.fill")
    }

    func addAlarm(hour: Int, minute: Int, label: String) {
        let nextIndex = (alarms.map(\.firmwareIndex).max() ?? 0) + 1
        let item = WatchAlarm(firmwareIndex: nextIndex, hour: hour, minute: minute, label: label.isEmpty ? "每天" : label, isEnabled: true)
        alarms.append(item)
        ble.sendCommand(XiaomiWearProtocol.buildAlarmUpdate(item))
        showToast("已添加并下发闹钟 \(item.formattedTime)", icon: "alarm.fill")
    }

    func deleteAlarm(_ alarm: WatchAlarm) {
        alarms.removeAll { $0.id == alarm.id }
        var disabled = alarm
        disabled.isEnabled = false
        ble.sendCommand(XiaomiWearProtocol.buildAlarmUpdate(disabled))
        showToast("已移除闹钟 \(alarm.formattedTime)", icon: "trash.fill")
    }

    func refreshAndPushWeather() {
        haptic(.light)
        Task {
            appendLog(.info, "正在请求 Open-Meteo 气象（免费免 Key）…")
            let latest = await weather.fetchLiveWeather()
            ble.sendCommand(XiaomiWearProtocol.buildWeatherPush(latest))
            showToast("已推表：\(latest.cityName) \(Int(latest.temperatureC.rounded()))° \(latest.conditionText)", icon: "sun.max.fill")
        }
    }

    // MARK: - HealthKit

    func syncFullHealthToHealthKit() {
        guard !isSyncingHealthKit else { return }
        #if FREE_SIGN_NO_HEALTHKIT
        commitHealthBundleNow()
        #else
        if !hasLiveWatchHealthData {
            showDemoHealthWriteAlert = true
        } else {
            commitHealthBundleNow()
        }
        #endif
    }

    /// 从 Apple 健康真实回读睡眠、心率、步数、HRV、血氧、VO2max 与 28 日负荷，直接驱动身体电量与训练负荷
    func refreshFromAppleHealth(silent: Bool = false) async {
        guard !isReadingHealthKit else { return }
        isReadingHealthKit = true
        defer { isReadingHealthKit = false }

        do {
            let history = try await healthKit.fetchRealHealthHistory()
            applyHealthKitHistory(history)
            let fmt = DateFormatter()
            fmt.dateFormat = "HH:mm"
            if history.matchedMetricsCount > 0 {
                if healthDataSource != .watchBLELive {
                    healthDataSource = .appleHealthHistory
                }
                lastSyncText = "健康实测 \(fmt.string(from: Date())) · 命中 \(history.matchedMetricsCount) 项"
                appendLog(.rx, "Apple 健康历史回读成功：命中 \(history.matchedMetricsCount) 项真实记录，已刷新身体电量与 7/28 日负荷")
                if !silent {
                    showToast("已读取 Apple 健康 \(history.matchedMetricsCount) 项真实数据", icon: "heart.text.square.fill")
                }
            } else {
                appendLog(.info, "Apple 健康授权成功，但近期暂无历史样本，保留本地预览展示")
                if !silent {
                    showToast("HealthKit 权限已通过，当前暂无历史样本", icon: "checkmark.shield.fill")
                }
            }
        } catch {
            appendLog(.warn, "Apple 健康回读未完成：\(error.localizedDescription)")
            if !silent {
                showToast("读取未完成：\(error.localizedDescription)", icon: "exclamationmark.triangle.fill")
            }
        }
    }

    func triggerAppleHealthRead() {
        haptic(.medium)
        Task {
            await refreshFromAppleHealth(silent: false)
        }
    }

    private func applyHealthKitHistory(_ h: HealthKitHistoryBundle) {
        var snap = dailySnapshot
        if let steps = h.todaySteps { snap.todaySteps = steps }
        if let kcal = h.todayActiveCalories { snap.activeCalories = kcal }
        if let dist = h.todayDistanceKm { snap.distanceKm = dist }
        if let hr = h.latestHeartRate { snap.currentHeartRate = hr }
        if !h.recentHeartRates.isEmpty { snap.heartRateHistory = h.recentHeartRates }
        if let rhr = h.latestRestingHR { snap.restingHeartRate = rhr }
        if let baseRHR = h.baseline28RestingHR { snap.baselineRestingHR = baseRHR }
        if let spo2 = h.latestSpO2 { snap.latestSpO2 = spo2 }
        if let minS = h.minSpO2 { snap.minSpO2 = minS }
        if let maxS = h.maxSpO2 { snap.maxSpO2 = maxS }
        if let hrv = h.latestHRVMs {
            snap.stress.hrvSDNNMs = hrv
            if let baseHRV = h.baseline28HRVMs, baseHRV > 1 {
                snap.baselineHRVMs = baseHRV
                snap.stress.hrvBaselineDeltaPercent = Int(((hrv - baseHRV) / baseHRV * 100.0).rounded())
            }
        }
        if let vo2 = h.latestVO2Max {
            snap.vo2Max = vo2
            snap.maximalMET = (vo2 / 3.5 * 10.0).rounded() / 10.0
        }
        if h.daily7ActiveLoads.count == 7 {
            snap.realDaily7Loads = h.daily7ActiveLoads
        }
        if let c28 = h.chronic28ActiveLoad {
            snap.realChronic28Load = c28
        }
        if let workout = h.latestWorkout {
            snap.latestWorkout = workout
        }
        dailySnapshot = snap

        if let realNight = h.sleepNight {
            sleepNights = [realNight]
        }
    }

    /// 触发系统 HealthKit 授权并立即回读真实历史数据（不写入示例假数据）
    func testHealthKitAuthorizationOnly() {
        guard !isSyncingHealthKit else { return }
        haptic(.light)
        isSyncingHealthKit = true
        Task {
            defer { self.isSyncingHealthKit = false }
            let ok = await healthKit.requestAuthorization()
            if ok {
                await refreshFromAppleHealth(silent: false)
            } else {
                appendLog(.warn, "HealthKit 授权未通过：\(healthKit.statusText)")
                showToast("HealthKit 授权失败，请检查签名权限", icon: "exclamationmark.triangle.fill")
            }
        }
    }

    func commitHealthBundleNow() {
        guard !isSyncingHealthKit else { return }
        haptic(.medium)
        isSyncingHealthKit = true
        Task {
            defer { self.isSyncingHealthKit = false }
            do {
                let summary = try await healthKit.saveFullDailyBundle(night: activeSleepNight, snapshot: dailySnapshot)
                appendLog(.rx, "HealthKit 全量提交成功: \(summary)")
                showToast(summary, icon: "heart.fill")
            } catch {
                #if FREE_SIGN_NO_HEALTHKIT
                exportHealthPayloadToClipboard()
                appendLog(.info, "免费自签兜底：已复制睡眠四分期与体能 JSON 到剪贴板（可由快捷指令写入 Apple 健康）")
                showToast("已复制健康 JSON 到剪贴板，可用快捷指令写入 Apple 健康", icon: "doc.on.clipboard.fill")
                #else
                appendLog(.warn, "HealthKit 写入失败: \(error.localizedDescription)")
                showToast("写入失败：请在系统健康中授予权限", icon: "exclamationmark.triangle.fill")
                #endif
            }
        }
    }

    func exportHealthPayloadToClipboard() {
        let night = activeSleepNight
        let payload: [String: Any] = [
            "sleepScore": night.score,
            "totalSleepMinutes": night.totalAsleepMinutes,
            "deepMinutes": night.minutes(for: .deep),
            "coreMinutes": night.minutes(for: .core),
            "remMinutes": night.minutes(for: .rem),
            "awakeMinutes": night.minutes(for: .awake),
            "heartRateBPM": dailySnapshot.currentHeartRate,
            "restingHR": dailySnapshot.restingHeartRate,
            "spo2Percent": dailySnapshot.latestSpO2,
            "hrvSDNNMs": dailySnapshot.stress.hrvSDNNMs,
            "stressAverage": dailySnapshot.stress.averageStress,
            "vo2Max": dailySnapshot.vo2Max,
            "steps": dailySnapshot.todaySteps
        ]
        if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted]),
           let str = String(data: data, encoding: .utf8) {
            UIPasteboard.general.string = str
        }
    }

    func commitBreathingMindfulSession(durationSeconds: TimeInterval) {
        let end = Date()
        let start = end.addingTimeInterval(-max(30, durationSeconds))
        Task {
            do {
                try await healthKit.saveMindfulSession(start: start, end: end)
                appendLog(.rx, "HealthKit 已写入正念呼吸 (\(Int(durationSeconds))s)")
                showToast("正念呼吸引导完成，已写入 Apple 健康", icon: "wind")
            } catch {
                appendLog(.warn, "正念分钟写入失败: \(error.localizedDescription)")
                showToast("呼吸已完成（未授权健康写入）", icon: "wind")
            }
        }
    }

    // MARK: - Auth Key & Lab

    func saveAuthKeyAndHandshake(_ hex: String) -> Bool {
        guard KeychainStore.saveAuthKey(hex) else {
            showToast("请输入有效的 32 位十六进制密钥", icon: "exclamationmark.triangle.fill")
            return false
        }
        appendLog(.info, "Auth Key 已安全写入本机 Keychain")
        ble.initiateAuthHandshakeIfAvailable()
        showToast("密钥已保存并尝试验证握手", icon: "key.fill")
        return true
    }

    func sendLabRawHex(_ hex: String, channel: K65WriteChannel? = nil) {
        if ble.sendRawHex(hex, channel: channel) {
            showToast("已下发自定义 HEX 帧", icon: "terminal.fill")
        } else {
            showToast("HEX 格式不正确", icon: "exclamationmark.triangle.fill")
        }
    }

    func exportAllLogsText() -> String {
        var lines: [String] = [
            "=== GlacierWatch K65 实机联调日志 ===",
            "设备: \(ble.connectedDeviceName) | 状态: \(ble.connectionPhase.title)",
            "厂商: \(ble.hardwareInfo.manufacturer ?? "-") | BLE栈: \(ble.hardwareInfo.bleStackRevision ?? "-") | HW: \(ble.hardwareInfo.hardwareRevision ?? "-")",
            "MAC: \(ble.hardwareInfo.macAddress ?? "-") | FDAB/0001: \(ble.hardwareInfo.wearSDPHex ?? "-") | FE95/0050: \(ble.hardwareInfo.miServiceVersionHex ?? "-")",
            "就绪通道: \(ble.availableWriteChannels.map(\.shortLabel).joined(separator: ", "))",
            "--- GATT ---"
        ]
        lines.append(contentsOf: ble.discoveredGATTDetails)
        lines.append("--- LOGS (新->旧) ---")
        lines.append(contentsOf: logs.map(\.formattedLine))
        return lines.joined(separator: "\n")
    }

    func copyAllLogsToClipboard() {
        UIPasteboard.general.string = exportAllLogsText()
        haptic(.light)
        showToast("已复制完整 GATT 与收发日志到剪贴板", icon: "doc.on.clipboard.fill")
    }

    // MARK: - Local Persistence

    private func loadPersistedState() {
        let ud = UserDefaults.standard
        if let raw = ud.string(forKey: DefaultsKey.watchFace), let wf = WatchFaceStyle(rawValue: raw) { selectedWatchFace = wf }
        if let data = ud.data(forKey: DefaultsKey.settings), let d = try? JSONDecoder().decode(WatchSettings.self, from: data) { settings = d }
        if let data = ud.data(forKey: DefaultsKey.alarms), let d = try? JSONDecoder().decode([WatchAlarm].self, from: data), !d.isEmpty { alarms = d }
        if let data = ud.data(forKey: DefaultsKey.appRules), let d = try? JSONDecoder().decode([NotificationAppRule].self, from: data), !d.isEmpty { appNotificationRules = d }
        if let data = ud.data(forKey: DefaultsKey.stageMapping), let d = try? JSONDecoder().decode(SleepStageEnumMapping.self, from: data) { stageMapping = d }
        if ud.object(forKey: DefaultsKey.appearance) != nil {
            let mode = ud.integer(forKey: DefaultsKey.appearance)
            forceDarkMode = mode == 0 ? nil : (mode == 2)
        }
    }

    private func persistWatchFace() { UserDefaults.standard.set(selectedWatchFace.rawValue, forKey: DefaultsKey.watchFace) }
    private func persistSettings() { if let d = try? JSONEncoder().encode(settings) { UserDefaults.standard.set(d, forKey: DefaultsKey.settings) } }
    private func persistAlarms() { if let d = try? JSONEncoder().encode(alarms) { UserDefaults.standard.set(d, forKey: DefaultsKey.alarms) } }
    private func persistAppRules() { if let d = try? JSONEncoder().encode(appNotificationRules) { UserDefaults.standard.set(d, forKey: DefaultsKey.appRules) } }
    private func persistStageMapping() { if let d = try? JSONEncoder().encode(stageMapping) { UserDefaults.standard.set(d, forKey: DefaultsKey.stageMapping) } }
    private func persistAppearance() {
        let code = forceDarkMode == nil ? 0 : (forceDarkMode == false ? 1 : 2)
        UserDefaults.standard.set(code, forKey: DefaultsKey.appearance)
    }
}
