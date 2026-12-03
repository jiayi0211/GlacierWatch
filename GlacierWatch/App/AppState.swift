import Foundation
import SwiftUI
import Combine
import UIKit

@MainActor
final class AppState: ObservableObject {
    @Published var selectedTab: MainTab = .overview
    @Published var selectedHealthSubTab: HealthSubTab = .sleep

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
    @Published var lastSyncText: String = "本地预览就绪 · 零云端传输"
    @Published var logs: [BLELogEntry] = []

    @Published var showPairingSheet: Bool = false
    @Published var showBreathingSheet: Bool = false
    @Published var showLabSheet: Bool = false
    @Published var toastMessage: String?
    @Published var toastIcon: String = "checkmark.circle.fill"
    @Published var forceDarkMode: Bool? = nil

    let ble = WatchBLEManager()
    let healthKit = HealthKitManager()
    let weather = WeatherService()

    private var cancellables = Set<AnyCancellable>()
    private var toastDismissTask: Task<Void, Never>?

    private enum DefaultsKey {
        static let watchFace = "glacierwatch.watchface"
        static let settings = "glacierwatch.settings"
        static let alarms = "glacierwatch.alarms"
        static let appRules = "glacierwatch.appRules"
        static let stageMapping = "glacierwatch.stageMapping"
    }

    init() {
        loadPersistedState()

        ble.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)
        healthKit.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)
        weather.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)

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
        guard !isSyncingBLE else { return }
        haptic(.medium)
        isSyncingBLE = true
        ble.sendCommand(XiaomiWearProtocol.buildDeviceStatusQuery())
        ble.sendCommand(XiaomiWearProtocol.buildFitnessSyncRequest())

        Task {
            try? await Task.sleep(nanoseconds: 850_000_000)
            let fmt = DateFormatter()
            fmt.dateFormat = "HH:mm"
            self.lastSyncText = "上次同步：\(fmt.string(from: Date())) · \(self.ble.connectionPhase.isLiveConnected ? "蓝牙直连" : "预览模式")"
            self.isSyncingBLE = false
            self.showToast(
                self.ble.connectionPhase.isLiveConnected ? "睡眠、压力与体征已通过蓝牙同步" : "预览同步完成（连表后自动拉取真实数据）",
                icon: "arrow.triangle.2.circlepath.circle.fill"
            )
        }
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
        ble.sendCommand(XiaomiWearProtocol.buildCalendarSync(eventCount: 3))
        showToast("近期日历日程已推送手表", icon: "calendar")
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

    func sendLabRawHex(_ hex: String) {
        if ble.sendRawHex(hex) {
            showToast("已下发自定义 HEX 帧", icon: "terminal.fill")
        } else {
            showToast("HEX 格式不正确", icon: "exclamationmark.triangle.fill")
        }
    }

    // MARK: - Local Persistence

    private func loadPersistedState() {
        let ud = UserDefaults.standard
        if let raw = ud.string(forKey: DefaultsKey.watchFace), let wf = WatchFaceStyle(rawValue: raw) { selectedWatchFace = wf }
        if let data = ud.data(forKey: DefaultsKey.settings), let d = try? JSONDecoder().decode(WatchSettings.self, from: data) { settings = d }
        if let data = ud.data(forKey: DefaultsKey.alarms), let d = try? JSONDecoder().decode([WatchAlarm].self, from: data), !d.isEmpty { alarms = d }
        if let data = ud.data(forKey: DefaultsKey.appRules), let d = try? JSONDecoder().decode([NotificationAppRule].self, from: data), !d.isEmpty { appNotificationRules = d }
        if let data = ud.data(forKey: DefaultsKey.stageMapping), let d = try? JSONDecoder().decode(SleepStageEnumMapping.self, from: data) { stageMapping = d }
    }

    private func persistWatchFace() { UserDefaults.standard.set(selectedWatchFace.rawValue, forKey: DefaultsKey.watchFace) }
    private func persistSettings() { if let d = try? JSONEncoder().encode(settings) { UserDefaults.standard.set(d, forKey: DefaultsKey.settings) } }
    private func persistAlarms() { if let d = try? JSONEncoder().encode(alarms) { UserDefaults.standard.set(d, forKey: DefaultsKey.alarms) } }
    private func persistAppRules() { if let d = try? JSONEncoder().encode(appNotificationRules) { UserDefaults.standard.set(d, forKey: DefaultsKey.appRules) } }
    private func persistStageMapping() { if let d = try? JSONEncoder().encode(stageMapping) { UserDefaults.standard.set(d, forKey: DefaultsKey.stageMapping) } }
}
