import Foundation
import SwiftUI
import Combine
import UIKit
import UniformTypeIdentifiers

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
    @Published var isFindingWatch: Bool = false
    @Published var healthDataSource: HealthDataSource = .demoPreview
    @Published var lastSyncText: String = "点击「一键同步手表」拉取真机实时数据"
    @Published var logs: [BLELogEntry] = []
    @Published var refinedWatchReport: HealthSignalRefinementEngine.RefinedWatchReport? = nil

    var hasLiveWatchHealthData: Bool {
        healthDataSource == .watchBLELive
    }

    @Published var showPairingSheet: Bool = false
    @Published var showBreathingSheet: Bool = false
    @Published var showLabSheet: Bool = false
    @Published var showTransitSheet: Bool = false
    @Published var toastMessage: String?
    @Published var toastIcon: String = "checkmark.circle.fill"
    @Published var forceDarkMode: Bool? = nil { didSet { persistAppearance() } }

    let ble = WatchBLEManager()
    let rawArchive = RawHealthArchive()
    let activityTransfer = XiaomiActivityTransferCoordinator()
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
    private var findWatchStopTask: Task<Void, Never>?
    private var archiveReprocessTask: Task<Void, Never>?
    private var activeNavCardID: UInt32 = 9527
    private var pendingWatchfaceSwitchIndex: Int? = nil

    private static let shortTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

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
        rawArchive.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)
        activityTransfer.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)
        healthKit.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)
        weather.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)
        calendar.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)
        notifications.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)
        transit.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)
        navigation.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)

        transit.bindNotificationService(notifications)
        navigation.bindNotificationService(notifications)

        // 骑行转向导航：递增卡片 UID 先清除上一条 (7,1) 再双格式直推新转向卡片 (7,0)，确保每次必震动亮屏且手机零弹窗！
        navigation.onPushTurnToWatchBLE = { [weak self] direction, headline, detail in
            guard let self else { return false }
            let prevID = self.activeNavCardID
            let nextID: UInt32 = prevID >= 9590 ? 9527 : (prevID + 1)
            self.activeNavCardID = nextID

            var frames: [K65CommandFrame] = []
            frames.append(contentsOf: XiaomiWearProtocol.buildDismissWatchNavigationPair(id: prevID))
            frames.append(contentsOf: XiaomiWearProtocol.buildDirectWatchNavigationPair(
                id: nextID,
                title: "\(direction.arrowEmoji) \(headline)",
                body: detail
            ))
            frames.append(XiaomiWearProtocol.buildNavigationMotorPulse())
            self.ble.enqueueCommands(frames)
            return self.ble.connectionPhase.isLiveConnected || KeychainStore.loadAuthKey() != nil
        }

        navigation.onClearTurnOnWatchBLE = { [weak self] in
            guard let self else { return }
            self.ble.enqueueCommands(XiaomiWearProtocol.buildDismissWatchNavigationPair(id: self.activeNavCardID))
        }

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
                let cards = XiaomiWearProtocol.buildDirectWatchNavigationPair(
                    id: 9601,
                    title: "🚇 即将到站 · \(destination)",
                    body: msg,
                    appName: "到站提醒"
                )
                self.ble.enqueueCommands(cards)
                self.showToast(msg, icon: "tram.fill")
            }
        }

        ble.onUnexpectedDisconnect = { [weak self] name in
            Task { @MainActor in
                guard let self else { return }
                self.activityTransfer.cancel(reason: "手表蓝牙连接断开")
                if self.settings.disconnectAlertEnabled {
                    self.notifications.fireWatchDisconnectAlert(deviceName: name)
                }
            }
        }

        ble.onLog = { [weak self] dir, msg in
            Task { @MainActor in self?.appendLog(dir, msg) }
        }

        ble.onParsedEvent = { [weak self] event in
            Task { @MainActor in
                self?.handleIncomingWatchEvent(event)
            }
        }

        ble.onActivityDecryptedSlice = { [weak self] plain, gen in
            Task { @MainActor in
                self?.activityTransfer.handleDecryptedActivitySlice(plain, sessionGeneration: gen)
            }
        }

        ble.onRehandshakeStarted = { [weak self] reason in
            Task { @MainActor in
                self?.activityTransfer.cancel(reason: "加密会话重握手：\(reason)")
            }
        }

        activityTransfer.onSendCommand = { [weak self] frame in
            self?.ble.sendCommand(frame)
        }

        activityTransfer.onResetL1Channel = { [weak self] in
            self?.ble.abortActivityL1Frame(reason: "L2 传输边界同步")
        }

        activityTransfer.onRealtimeStreamPauseChanged = { [weak self] paused in
            self?.ble.setRealtimeStreamPausedForActivitySync(paused)
        }

        activityTransfer.onLog = { [weak self] dir, msg in
            Task { @MainActor in self?.appendLog(dir, msg) }
        }

        activityTransfer.onSyncFinished = { [weak self] report in
            Task { @MainActor in
                guard let self else { return }
                self.reprocessRawHealthArchive(announceToast: report.savedFiles > 0)
            }
        }

        if !rawArchive.entries.isEmpty {
            reprocessRawHealthArchive(announceToast: false)
        }

        appendLog(.info, "GlacierWatch 启动 · XiaomiBleProtocolV1 + 0053 无损健康档案栈已就绪")
        appendLog(.info, "骑行纯手表静默转向导航已默认开启（手机零弹窗 · 直推手表屏幕震动）")
    }

    // MARK: - Live Watch Event Synchronization

    private func handleIncomingWatchEvent(_ event: XiaomiParsedEvent) {
        let nowStr = Self.shortTimeFormatter.string(from: Date())
        switch event {
        case .authConfirmed:
            healthDataSource = .watchBLELive
            lastSyncText = "加密直连就绪 \(nowStr) · 正在同步手表数据…"
            showToast("Redmi Watch 2 加密握手成功，正在全量同步", icon: "checkmark.shield.fill")

        case .battery(let level, let isCharging):
            var snap = dailySnapshot
            snap.batteryPercent = level
            snap.hasRealBatteryTelemetry = true
            snap.estimatedDaysRemaining = max(1, Int((Double(level) / 100.0 * 11.0).rounded()))
            dailySnapshot = snap
            healthDataSource = .watchBLELive
            let chargeTag = (isCharging ?? ble.hardwareInfo.isCharging) ? " · 充电中" : ""
            lastSyncText = "手表实时 \(nowStr) · 电量 \(level)%\(chargeTag)"

        case .basicDeviceState(let isCharging, let batteryLevel, _, _):
            if let lvl = batteryLevel, lvl > 0 {
                var snap = dailySnapshot
                snap.batteryPercent = max(0, min(100, lvl))
                snap.hasRealBatteryTelemetry = true
                snap.estimatedDaysRemaining = max(1, Int((Double(snap.batteryPercent) / 100.0 * 11.0).rounded()))
                dailySnapshot = snap
            }
            healthDataSource = .watchBLELive
            let chargeTag = isCharging ? " · 充电中" : ""
            lastSyncText = "手表实时 \(nowStr) · 电量 \(dailySnapshot.batteryPercent)%\(chargeTag)"

        case .deviceInfo(_, let firmware, let model):
            healthDataSource = .watchBLELive
            if !firmware.isEmpty {
                lastSyncText = "手表实时 \(nowStr) · \(model.isEmpty ? "K65" : model) v\(firmware)"
            }

        case .realTimeStats(let steps, let calories, let heartRate, let standingHours, let distanceMeters):
            var snap = dailySnapshot
            if let steps, steps >= 0 {
                snap.todaySteps = steps
                if distanceMeters == nil {
                    snap.distanceKm = (Double(steps) * 0.00072 * 10.0).rounded() / 10.0
                }
            }
            if let calories, calories >= 0 {
                snap.activeCalories = calories
            }
            if let heartRate, heartRate > 25 && heartRate < 240 {
                snap.currentHeartRate = heartRate
                if snap.heartRateHistory.last != heartRate {
                    snap.heartRateHistory.append(heartRate)
                    if snap.heartRateHistory.count > 16 {
                        snap.heartRateHistory.removeFirst(snap.heartRateHistory.count - 16)
                    }
                }
            }
            if let standingHours, standingHours >= 0 {
                snap.standHours = standingHours
            }
            if let distM = distanceMeters, distM > 0 {
                snap.distanceKm = (Double(distM) / 1000.0 * 10.0).rounded() / 10.0
            }
            dailySnapshot = snap
            healthDataSource = .watchBLELive
            lastSyncText = "手表实时 \(nowStr) · \(snap.todaySteps) 步 · 心率 \(snap.currentHeartRate)"

        case .activityFileList(let subtype, let ids, let status, let isMalformed):
            activityTransfer.handleFileListResponse(subtype: subtype, ids: ids, status: status, isMalformed: isMalformed)

        case .watchfaceList(let items):
            if let active = items.first(where: \.isActive) {
                lastSyncText = "手表实时 \(nowStr) · 当前表盘「\(active.displayTitle)」"
            }
            if let req = pendingWatchfaceSwitchIndex, !items.isEmpty {
                pendingWatchfaceSwitchIndex = nil
                let chosenIdx: Int
                if req < 0 {
                    let cur = items.firstIndex(where: \.isActive) ?? 0
                    chosenIdx = (cur + 1) % items.count
                } else {
                    chosenIdx = req % items.count
                }
                selectInstalledWatchface(items[chosenIdx])
            }

        case .callControlFromWatch:
            if isFindingWatch {
                isFindingWatch = false
                findWatchStopTask?.cancel()
                showToast("已在手表端停止寻表震动", icon: "checkmark.circle.fill")
            }

        case .alarmList(let watchAlarms):
            self.alarms = watchAlarms
            appendLog(.rx, "已同步真表闹钟列表（共 \(watchAlarms.count) 个）")

        case .alarmActionAck(let subtype, _, let status):
            if let st = status, st != 0 {
                showToast("手表闹钟写入返回错误 (code=\(st))", icon: "exclamationmark.triangle.fill")
            } else if subtype == 1 {
                showToast("新闹钟已写入 Redmi Watch 2", icon: "alarm.fill")
            }

        case .quietModeStatus(let enabled, _, let status):
            if let st = status, st != 0 {
                showToast("K65 固件不支持手机反控勿扰 (code=\(st))，请在手表下滑控制中心切换", icon: "moon.zzz")
            } else {
                settings.dndEnabled = enabled
            }

        case .watchfaceDeleteAck:
            showToast("已从手表删除用户表盘", icon: "trash.fill")

        case .watchfaceInstallResult(_, let code):
            if code == 2 || code == 3 {
                showToast("自定义表盘已刷入并启用！", icon: "applewatch.watchface")
            } else {
                showToast("表盘安装失败 (code=\(code))，请确认是 Redmi Watch 2 专用 .bin", icon: "exclamationmark.triangle.fill")
            }

        default:
            break
        }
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
        if logs.count > 140 { logs.removeLast(logs.count - 140) }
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

    // MARK: - Zero-Confirmation 1-Tap Watch Sync (`syncAllFromWatchNow`)

    func syncAllFromWatchNow() {
        Task { await syncAllFromWatchAsync() }
    }

    func performFullSync() {
        syncAllFromWatchNow()
    }

    func performFullSyncAsync() async {
        await syncAllFromWatchAsync()
    }

    /// 零二次确认一键全量同步手表数据：电量、充电/佩戴状态、固件、实时步数/热量/心率、真表表盘列表与时间校准
    func syncAllFromWatchAsync() async {
        guard !isSyncingBLE else { return }
        haptic(.medium)
        isSyncingBLE = true
        defer { isSyncingBLE = false }

        // 若当前尚未连接蓝牙，先尝试从 iOS 共享 GATT 池零断连自动取回并直连 Redmi Watch 2
        if !ble.connectionPhase.isLiveConnected {
            _ = ble.retrieveSystemConnectedWatches()
            if let target = ble.discoveredDevices.first(where: { $0.isSystemConnected || $0.isK65Matched }) {
                ble.connect(deviceID: target.id)
            }
        }

        if ble.connectionPhase.isLiveConnected {
            let syncSuite: [K65CommandFrame] = [
                XiaomiWearProtocol.buildBatteryQuery(),
                XiaomiWearProtocol.buildBasicDeviceStateQuery(),
                XiaomiWearProtocol.buildDeviceInfoQuery(),
                XiaomiWearProtocol.buildWatchfaceListQuery(),
                XiaomiWearProtocol.buildAlarmsQuery(),
                XiaomiWearProtocol.buildQuietModeQuery(),
                XiaomiWearProtocol.buildCurrentTimeSync()
            ]
            ble.enqueueCommands(syncSuite)
            // 统一由 BLE 实时流门控处理：0053 同步暂停期间绝不强行重开 (8,45)
            ble.requestRealtimeStreamEnabled(true)

            // 若已完成加密握手且当前无 0053 拉取任务，串联启动无损原始健康文件拉取
            if ble.connectionPhase.isEncryptedReady && !activityTransfer.phase.isRunning {
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 900_000_000)
                    if self.ble.connectionPhase.isEncryptedReady && !self.activityTransfer.phase.isRunning {
                        self.syncRawHealthFiles(silentIfDisconnected: true)
                    }
                }
            }
        }

        #if !FREE_SIGN_NO_HEALTHKIT
        if healthKit.isAuthorized || healthDataSource == .appleHealthHistory {
            await refreshFromAppleHealth(silent: true)
        }
        #endif

        try? await Task.sleep(nanoseconds: 600_000_000)
        let nowStr = Self.shortTimeFormatter.string(from: Date())

        if ble.connectionPhase.isEncryptedReady || healthDataSource == .watchBLELive {
            lastSyncText = "已同步手表 \(nowStr) · 电量 \(dailySnapshot.batteryPercent)% · \(dailySnapshot.todaySteps) 步"
            showToast(
                "已同步手表：电量 \(dailySnapshot.batteryPercent)% · \(dailySnapshot.todaySteps) 步 · 心率 \(dailySnapshot.currentHeartRate)",
                icon: "arrow.triangle.2.circlepath.circle.fill"
            )
        } else if ble.connectionPhase == .connecting || ble.connectionPhase == .authenticating {
            lastSyncText = "正在握手同步 \(nowStr) · Redmi Watch 2"
            showToast("正在与手表建立加密会话并自动同步全量数据…", icon: "dot.radiowaves.left.and.right")
        } else if KeychainStore.loadAuthKey() == nil {
            showToast("请先点右上角「蓝牙配对」填入 32 位 Auth Key", icon: "key.fill")
        } else if healthDataSource == .appleHealthHistory {
            lastSyncText = "已刷新健康 \(nowStr) · 等待连接手表"
            showToast("已刷新本地健康记录（手表未在蓝牙连接范围）", icon: "arrow.triangle.2.circlepath")
        } else {
            showToast("未检测到已连手表，请点右上角「蓝牙配对」连接 Redmi Watch 2", icon: "applewatch.radiowaves.left.and.right")
        }
    }

    // MARK: - Real Watchface Switching & Watch Controls

    func refreshInstalledWatchfaces() {
        haptic(.light)
        ble.sendCommand(XiaomiWearProtocol.buildWatchfaceListQuery())
        showToast("正在从手表读取已安装表盘列表…", icon: "applewatch.watchface")
    }

    func selectInstalledWatchface(_ item: InstalledWatchfaceItem) {
        haptic(.medium)
        for idx in ble.installedWatchfaces.indices {
            ble.installedWatchfaces[idx].isActive = (ble.installedWatchfaces[idx].id == item.id)
        }
        ble.sendCommand(XiaomiWearProtocol.buildSetWatchFaceByID(item.id, displayName: item.displayTitle))
        showToast("已切换真表表盘：\(item.displayTitle)", icon: "applewatch")
    }

    func deleteInstalledWatchface(_ item: InstalledWatchfaceItem) {
        guard item.canDelete && !item.isActive else {
            showToast("无法删除系统内置或当前正在使用的表盘", icon: "exclamationmark.triangle.fill")
            return
        }
        haptic(.medium)
        ble.sendCommand(XiaomiWearProtocol.buildWatchfaceDelete(item.id, displayName: item.displayTitle))
        showToast("正在从手表移除「\(item.displayTitle)」…", icon: "trash")
    }

    func installWatchfaceBinary(from url: URL) {
        haptic(.medium)
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let data = try Data(contentsOf: url)
            if let err = ble.startWatchfaceBinaryInstall(data: data, fallbackName: url.lastPathComponent) {
                showToast(err, icon: "exclamationmark.triangle.fill")
            } else {
                showToast("开始通过 0055 通道刷入表盘（请保持屏幕常亮）", icon: "arrow.down.circle.fill")
            }
        } catch {
            showToast("读取表盘文件失败：\(error.localizedDescription)", icon: "exclamationmark.triangle.fill")
        }
    }

    func installCompiledWatchface(_ compiled: K65CompiledWatchface) {
        haptic(.medium)
        appendLog(.info, "[冰川表盘工坊] 编译完成 id=\(compiled.faceID) name=\(compiled.name) size=\(compiled.formattedSizeText) (\(compiled.componentCount) 组件)")
        if let err = ble.startWatchfaceBinaryInstall(data: compiled.binaryData, fallbackName: "\(compiled.name).bin") {
            showToast(err, icon: "exclamationmark.triangle.fill")
        } else {
            showToast("已生成「\(compiled.name)」(\(compiled.formattedSizeText))，正在刷入 Redmi Watch 2…", icon: "applewatch.watchface")
        }
    }

    func selectWatchFace(_ style: WatchFaceStyle) {
        haptic(.medium)
        selectedWatchFace = style
        let styleIdx = WatchFaceStyle.allCases.firstIndex(of: style) ?? 0
        if !ble.installedWatchfaces.isEmpty {
            let target = ble.installedWatchfaces[styleIdx % ble.installedWatchfaces.count]
            selectInstalledWatchface(target)
        } else {
            pendingWatchfaceSwitchIndex = styleIdx
            ble.sendCommand(XiaomiWearProtocol.buildWatchfaceListQuery())
            showToast("正在读取真表表盘并切换…", icon: "applewatch")
        }
    }

    func cycleWatchFace() {
        let all = WatchFaceStyle.allCases
        if let idx = all.firstIndex(of: selectedWatchFace) {
            selectedWatchFace = all[(idx + 1) % all.count]
        }
        if !ble.installedWatchfaces.isEmpty {
            haptic(.medium)
            let activeIdx = ble.installedWatchfaces.firstIndex(where: \.isActive) ?? 0
            let nextIdx = (activeIdx + 1) % ble.installedWatchfaces.count
            selectInstalledWatchface(ble.installedWatchfaces[nextIdx])
        } else {
            haptic(.medium)
            pendingWatchfaceSwitchIndex = -1
            ble.sendCommand(XiaomiWearProtocol.buildWatchfaceListQuery())
            showToast("正在读取真表表盘列表并自动切换…", icon: "applewatch")
        }
    }

    func triggerFindWatch() {
        if isFindingWatch {
            stopFindWatch()
            return
        }
        haptic(.heavy)
        isFindingWatch = true
        var frames: [K65CommandFrame] = [
            XiaomiWearProtocol.buildDirectMotorVibrationBurst(),
            XiaomiWearProtocol.buildFindWatch(ring: true)
        ]
        frames.append(contentsOf: XiaomiWearProtocol.buildFindWatchIncomingCallAlertFrames(ring: true))
        ble.enqueueCommands(frames)
        showToast("手表正在强震亮屏（再点一次或点表屏即可停止）", icon: "bell.and.waves.left.and.right.fill")

        findWatchStopTask?.cancel()
        findWatchStopTask = Task {
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            if !Task.isCancelled && self.isFindingWatch {
                self.stopFindWatch(silentToast: true)
            }
        }
    }

    func stopFindWatch(silentToast: Bool = false) {
        haptic(.light)
        isFindingWatch = false
        findWatchStopTask?.cancel()
        var frames: [K65CommandFrame] = [
            XiaomiWearProtocol.buildFindWatch(ring: false)
        ]
        frames.append(contentsOf: XiaomiWearProtocol.buildFindWatchIncomingCallAlertFrames(ring: false))
        ble.enqueueCommands(frames)
        if !silentToast {
            showToast("已停止找手表震动", icon: "bell.slash.fill")
        }
    }

    func triggerRemoteCamera() {
        haptic(.light)
        ble.sendCommand(XiaomiWearProtocol.buildRemoteCameraTrigger(enabled: true))
        showToast("表端遥控拍照快门已开启", icon: "camera.fill")
    }

    func toggleDND() {
        haptic(.light)
        settings.dndEnabled.toggle()
        let target = settings.dndEnabled
        ble.enqueueCommands([
            XiaomiWearProtocol.buildQuietMode(enabled: target),
            XiaomiWearProtocol.buildDNDSyncWithPhone(target),
            XiaomiWearProtocol.buildQuietModeQuery()
        ])
        showToast(target ? "已下发手表勿扰开启（正在回读确认）" : "已下发手表勿扰关闭（正在回读确认）", icon: "moon.fill")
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
        ble.enqueueCommands([
            XiaomiWearProtocol.buildHealthMonitorSync(settings: settings),
            XiaomiWearProtocol.buildSpo2MonitorSync(enabled: settings.nightSpO2Enabled),
            XiaomiWearProtocol.buildStressMonitorSync(enabled: settings.allDayStressAndHRVEnabled, highAlert: settings.highStressAlertEnabled),
            XiaomiWearProtocol.buildStandingMonitorSync(enabled: settings.sedentaryReminderEnabled)
        ])
        showToast("心率/血氧/压力/久坐监测配置已加密下发", icon: "waveform.path.ecg")
    }

    func syncUserBodyProfile() {
        haptic(.light)
        ble.sendCommand(XiaomiWearProtocol.buildUserProfileSync(settings.bodyProfile))
        showToast("体能档案已下发手表（校准 VO2max 与热量）", icon: "figure.run")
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
                showToast("已读取并加密推送 \(events.count) 条近期日历日程", icon: "calendar.badge.checkmark")
            }
        }
    }

    // MARK: - Smart Local Reminders & Silent Watch-Only Cycling Navigation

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
            showToast("智能本地提醒已更新", icon: "bell.badge.fill")
        }
    }

    func triggerTestANCSWatchNotification() {
        haptic(.medium)
        if ble.connectionPhase.isLiveConnected || KeychainStore.loadAuthKey() != nil {
            var frames: [K65CommandFrame] = [XiaomiWearProtocol.buildDirectMotorVibrationBurst()]
            frames.append(contentsOf: XiaomiWearProtocol.buildDismissWatchNavigationPair(id: 9602))
            frames.append(contentsOf: XiaomiWearProtocol.buildDirectWatchNavigationPair(
                id: 9602,
                title: "GlacierWatch 加密直推测试",
                body: "手表震动与自动亮屏已就绪（手机零弹窗打扰）",
                appName: "GlacierWatch"
            ))
            ble.enqueueCommands(frames)
            showToast("已加密直推测试卡片与震动脉冲至手表", icon: "applewatch.radiowaves.left.and.right")
            return
        }
        Task {
            let ok = await notifications.requestAuthorization()
            guard ok else {
                showToast("请先连接手表或允许通知权限", icon: "exclamationmark.triangle.fill")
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
            if !navigation.watchOnlySilentOnPhone {
                _ = await notifications.requestAuthorization()
            }
            navigation.startNavigation(to: place, mode: mode)
            let msg = navigation.watchOnlySilentOnPhone
                ? "骑行导航已开启：前往「\(place.name)」，仅震动手表亮屏（手机零弹窗）"
                : "转向导航已开启：前往「\(place.name)」"
            showToast(msg, icon: "arrow.triangle.turn.up.right.diamond.fill")
        }
    }

    func stopTurnNavigation() {
        haptic(.light)
        navigation.stopNavigation()
        showToast("已结束转向导航并关闭后台定位", icon: "flag.checkered")
    }

    func sendDemoTurnPromptToWatch() {
        haptic(.medium)
        Task {
            if !navigation.watchOnlySilentOnPhone {
                let ok = await notifications.requestAuthorization()
                guard ok else {
                    showToast("请先允许通知权限，或开启「仅推手表震动亮屏」", icon: "exclamationmark.triangle.fill")
                    return
                }
            }
            let pushedBLE = navigation.sendDemoTurnToWatch()
            if pushedBLE {
                showToast("已加密直推模拟转向至手表屏幕（手机零弹窗）", icon: "arrow.turn.up.right")
            } else if navigation.watchOnlySilentOnPhone {
                showToast("模拟转向已生成（连接手表后将直接震动亮屏）", icon: "applewatch.radiowaves.left.and.right")
            } else {
                showToast("已发送模拟转向通知", icon: "arrow.turn.up.right")
            }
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
        }
        ble.sendCommand(XiaomiWearProtocol.buildScreenOnNotifications(true))
        showToast("已更新消息白名单规则", icon: "checkmark.shield.fill")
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

    /// 短信规则实时测试：放行的验证码直接加密推表震动验证，拦截的广告保持静默不震手表
    func testSMSRuleOnWatch(sample: String, verdict: SMSFilterVerdict) {
        haptic(.medium)
        switch verdict {
        case .allow:
            var frames: [K65CommandFrame] = [XiaomiWearProtocol.buildNavigationMotorPulse()]
            frames.append(contentsOf: XiaomiWearProtocol.buildDismissWatchNavigationPair(id: 9603))
            frames.append(contentsOf: XiaomiWearProtocol.buildDirectWatchNavigationPair(
                id: 9603,
                title: "短信放行验证",
                body: sample,
                appName: "短信验证码"
            ))
            ble.enqueueCommands(frames)
            showToast("验证码命中白名单：已加密推表震动", icon: "checkmark.circle.fill")
        case .blockJunk(let matched):
            showToast("命中屏蔽词「\(matched.first ?? "营销")」：已静默拦截，手表不震动", icon: "hand.raised.slash.fill")
        }
    }

    // MARK: - Alarms (Real Watch Bidirectional Sync: 17,0 / 17,1 / 17,2 / 17,4)

    func refreshAlarmsFromWatch() {
        haptic(.light)
        ble.sendCommand(XiaomiWearProtocol.buildAlarmsQuery())
        showToast("正在从手表读取真实闹钟…", icon: "alarm.fill")
    }

    func toggleAlarm(_ alarm: WatchAlarm) {
        guard let idx = alarms.firstIndex(where: { $0.id == alarm.id }) else { return }
        haptic(.light)
        alarms[idx].isEnabled.toggle()
        let updated = alarms[idx]
        if updated.firmwareIndex > 0 {
            ble.sendCommand(XiaomiWearProtocol.buildAlarmUpdate(updated))
        } else {
            ble.sendCommand(XiaomiWearProtocol.buildAlarmCreate(updated))
        }
        showToast("闹钟 \(updated.formattedTime) \(updated.isEnabled ? "已开启" : "已关闭")", icon: "alarm.fill")
    }

    func addAlarm(hour: Int, minute: Int, label: String, repeatMask: UInt8 = 0x7F) {
        haptic(.medium)
        let nextIndex = (alarms.map(\.firmwareIndex).max() ?? 0) + 1
        let item = WatchAlarm(
            firmwareIndex: nextIndex,
            hour: hour,
            minute: minute,
            label: label.isEmpty ? "每天" : label,
            isEnabled: true,
            repeatMask: repeatMask
        )
        alarms.append(item)
        // 关键修复：新建闹钟必须发 Clock.ADD_CLOCK (17,1)，手表分配真实 ID 后自动 (17,0) 回读对齐！
        ble.sendCommand(XiaomiWearProtocol.buildAlarmCreate(item))
        showToast("正在向手表新建闹钟 \(item.formattedTime)…", icon: "alarm.fill")
    }

    func deleteAlarm(_ alarm: WatchAlarm) {
        haptic(.light)
        alarms.removeAll { $0.id == alarm.id }
        ble.sendCommand(XiaomiWearProtocol.buildAlarmDelete(alarm))
        showToast("已从手表移除闹钟 \(alarm.formattedTime)", icon: "trash.fill")
    }

    func refreshAndPushWeather() {
        haptic(.light)
        Task {
            appendLog(.info, "正在请求 Open-Meteo 气象（免费免 Key）…")
            let latest = await weather.fetchLiveWeather()
            ble.sendCommand(XiaomiWearProtocol.buildWeatherPush(latest))
            showToast("已加密推表：\(latest.cityName) \(Int(latest.temperatureC.rounded()))° \(latest.conditionText)", icon: "sun.max.fill")
        }
    }

    // MARK: - HealthKit (Zero Secondary Confirmation)

    func syncFullHealthToHealthKit() {
        guard !isSyncingHealthKit else { return }
        commitHealthBundleNow()
    }

    func refreshFromAppleHealth(silent: Bool = false) async {
        guard !isReadingHealthKit else { return }
        isReadingHealthKit = true
        defer { isReadingHealthKit = false }

        do {
            let history = try await healthKit.fetchRealHealthHistory()
            applyHealthKitHistory(history)
            let nowStr = Self.shortTimeFormatter.string(from: Date())
            if history.matchedMetricsCount > 0 {
                if healthDataSource != .watchBLELive {
                    healthDataSource = .appleHealthHistory
                    lastSyncText = "健康实测 \(nowStr) · 命中 \(history.matchedMetricsCount) 项"
                }
                appendLog(.rx, "Apple 健康历史回读成功：命中 \(history.matchedMetricsCount) 项真实记录")
                if !silent {
                    showToast("已读取 Apple 健康 \(history.matchedMetricsCount) 项真实数据", icon: "heart.text.square.fill")
                }
            } else {
                appendLog(.info, "Apple 健康授权成功，近期暂无历史样本")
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
        if healthDataSource != .watchBLELive {
            if let steps = h.todaySteps { snap.todaySteps = steps }
            if let kcal = h.todayActiveCalories { snap.activeCalories = kcal }
            if let dist = h.todayDistanceKm { snap.distanceKm = dist }
            if let hr = h.latestHeartRate { snap.currentHeartRate = hr }
        }
        if !h.recentHeartRates.isEmpty && healthDataSource != .watchBLELive {
            snap.heartRateHistory = h.recentHeartRates
        }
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
                let summary = try await healthKit.saveFullDailyBundle(
                    night: activeSleepNight,
                    snapshot: dailySnapshot,
                    isLiveWatchData: hasLiveWatchHealthData
                )
                appendLog(.rx, "HealthKit 全量提交成功: \(summary)")
                showToast(summary, icon: "heart.fill")
            } catch {
                #if FREE_SIGN_NO_HEALTHKIT
                exportHealthPayloadToClipboard()
                appendLog(.info, "免费自签兜底：已复制睡眠四分期与体能 JSON 到剪贴板")
                showToast("已复制健康 JSON 到剪贴板", icon: "doc.on.clipboard.fill")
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

    // MARK: - 0053 Raw Health File Sync & Signal Refinement (Stage 1)

    /// 触发 `0xFE95/0x0053` 无损拉取 K65 原始健康二进制文件（先暂停 (8,45) 实时流，绝不发 (8,5) 删表内数据）
    func syncRawHealthFiles(silentIfDisconnected: Bool = false) {
        guard ble.connectionPhase.isEncryptedReady else {
            if !silentIfDisconnected {
                showToast("请先连接 Redmi Watch 2 并完成加密握手", icon: "applewatch.radiowaves.left.and.right")
            }
            return
        }
        guard !activityTransfer.phase.isRunning else {
            if !silentIfDisconnected {
                showToast("原始健康文件正在拉取中…", icon: "arrow.down.circle")
            }
            return
        }
        activityTransfer.startSync(
            archive: rawArchive,
            deviceModel: ble.hardwareInfo.modelCode ?? "midr.watch.k65",
            firmwareVersion: ble.hardwareInfo.firmwareVersion,
            sessionGeneration: ble.activitySessionGeneration,
            pauseRealtimeStream: true
        )
        if !silentIfDisconnected {
            showToast("正在通过 0053 通道无损拉取原始健康文件…", icon: "waveform.path.ecg")
        }
    }

    /// 对本地已归档的原始二进制文件在后台线程完成磁盘读取、SHA/CRC 校验、容错解析与精算（主线程零磁盘 I/O，取消可直达后台循环）
    func reprocessRawHealthArchive(announceToast: Bool = false) {
        guard !rawArchive.entries.isEmpty else {
            if announceToast {
                showToast("当前尚无已归档的原始健康文件", icon: "tray")
            }
            return
        }

        // R7 + R10 修复：主线程仅取纯内存候选描述符（零读盘），在后台先做实体 SHA/CRC 校验再选出最新完好副本并回写损坏诊断
        let descriptors = rawArchive.makeProcessingDescriptors()
        let mappingSnapshot = stageMapping
        archiveReprocessTask?.cancel()
        archiveReprocessTask = Task.detached(priority: .userInitiated) { [weak self] in
            let now = Date()
            let batch = RawHealthArchive.loadVerifiedProcessingItems(from: descriptors, now: now)
            guard !Task.isCancelled else { return }
            let output = HealthSignalRefinementEngine.processArchiveSnapshot(
                batch.items,
                stageMapping: mappingSnapshot,
                now: now
            )
            guard !Task.isCancelled else { return }
            var mergedDiagnostics = batch.integrityFailureDiagnostics
            for (k, v) in output.diagnosticUpdates {
                mergedDiagnostics[k] = v
            }
            await MainActor.run {
                guard let self else { return }
                self.rawArchive.batchUpdateParseDiagnostics(mergedDiagnostics)
                self.applyRefinedArchiveOutput(output, announceToast: announceToast)
            }
        }
    }

    private func applyRefinedArchiveOutput(
        _ output: HealthSignalRefinementEngine.ArchiveProcessingOutput,
        announceToast: Bool
    ) {
        let report = output.report
        let refinedNight = output.sleepNight
        let patch = output.dailyPatch
        refinedWatchReport = report

        let wasDemoPreview = (healthDataSource == .demoPreview)
        var snap = dailySnapshot
        // R6 修复：从演示预览切换到真机数据（含仅有睡眠夜报的情况）时，完整清除全部演示标量与数组，杜绝虚构心率/血氧/压力/HRV 残留！
        if wasDemoPreview && (patch.hasAnyRealMetric || refinedNight != nil) {
            snap.todaySteps = 0
            snap.activeCalories = 0
            snap.distanceKm = 0
            snap.standHours = 0
            snap.currentHeartRate = 0
            snap.restingHeartRate = 0
            snap.heartRateHistory = []
            snap.latestSpO2 = 0
            snap.minSpO2 = 0
            snap.maxSpO2 = 0
            snap.spo2History = []
            snap.stress.averageStress = 0
            snap.stress.gradeText = "--"
            snap.stress.allDayBuckets = []
            snap.stress.hrvSDNNMs = 0
            snap.stress.hrvBaselineDeltaPercent = 0
            snap.hasRealWatchHRV = false
            snap.isHRVHealthKitEligible = false
            snap.hrvHealthKitSDNNMs = nil
            snap.watchHRVRMSSDMs = nil
            snap.hrvMeasurementStart = nil
            snap.hrvMeasurementEnd = nil
            snap.hrvSourceFileIDHex = nil
        }

        if let steps = patch.todaySteps {
            snap.todaySteps = wasDemoPreview ? steps : max(snap.todaySteps, steps)
            snap.distanceKm = (Double(snap.todaySteps) * 0.00072 * 10.0).rounded() / 10.0
        }
        if let kcal = patch.activeCalories { snap.activeCalories = kcal }
        if let stand = patch.standHours { snap.standHours = stand }
        if let restHR = patch.restingHeartRate { snap.restingHeartRate = restHR }
        if let curHR = patch.currentHeartRate { snap.currentHeartRate = curHR }
        if let hrHist = patch.heartRateHistory, !hrHist.isEmpty { snap.heartRateHistory = hrHist }
        if let spo2 = patch.latestSpO2 { snap.latestSpO2 = spo2 }
        if let minS = patch.minSpO2 { snap.minSpO2 = minS }
        if let maxS = patch.maxSpO2 { snap.maxSpO2 = maxS }
        if let spo2Hist = patch.spo2History, !spo2Hist.isEmpty { snap.spo2History = spo2Hist }
        if let avgStress = patch.averageStress {
            snap.stress.averageStress = avgStress
            snap.stress.gradeText = avgStress < 35 ? "轻松" : (avgStress < 55 ? "适中" : "偏高")
        }
        if let buckets = patch.stressBuckets, !buckets.isEmpty {
            snap.stress.allDayBuckets = buckets
        }

        // R1 & R6 修复：同步或彻底清除 HRV 展示值与单窗 HealthKit 写入资格，杜绝旧 SDNN 数值残留
        if patch.hrvIsFromRealRR, let sdnn = patch.hrvSDNNMs {
            snap.stress.hrvSDNNMs = sdnn
            snap.hasRealWatchHRV = true
            snap.isHRVHealthKitEligible = patch.hrvIsHealthKitEligible
            snap.hrvHealthKitSDNNMs = patch.hrvHealthKitSDNNMs
            snap.watchHRVRMSSDMs = patch.hrvRMSSDMs
            snap.hrvMeasurementStart = patch.hrvWindowStart
            snap.hrvMeasurementEnd = patch.hrvWindowEnd
            snap.hrvSourceFileIDHex = patch.hrvSourceFileIDHex
            if let base = snap.baselineHRVMs, base > 0 {
                snap.stress.hrvBaselineDeltaPercent = Int(((sdnn - base) / base * 100.0).rounded())
            }
        } else {
            if healthDataSource == .watchBLELive || wasDemoPreview {
                snap.stress.hrvSDNNMs = 0
                snap.stress.hrvBaselineDeltaPercent = 0
            }
            snap.hasRealWatchHRV = false
            snap.isHRVHealthKitEligible = false
            snap.hrvHealthKitSDNNMs = nil
            snap.watchHRVRMSSDMs = nil
            snap.hrvMeasurementStart = nil
            snap.hrvMeasurementEnd = nil
            snap.hrvSourceFileIDHex = nil
        }
        dailySnapshot = snap

        if let refinedNight {
            if let first = sleepNights.first, first.title.contains("K65 原始精算") {
                sleepNights[0] = refinedNight
            } else {
                sleepNights.insert(refinedNight, at: 0)
            }
        }

        if patch.hasAnyRealMetric || refinedNight != nil {
            healthDataSource = .watchBLELive
            let nowStr = Self.shortTimeFormatter.string(from: Date())
            lastSyncText = "原始精算 \(nowStr) · \(report.badgeSummary)"
        }

        appendLog(.info, "[精算引擎] 完整 \(report.parsedFileCount) / 部分 \(report.partialFileCount) / 未支持 \(report.unsupportedFileCount) / 异常 \(report.corruptedFileCount) · \(report.badgeSummary)")
        if announceToast {
            showToast("原始健康精算完成：\(report.badgeSummary)", icon: "waveform.path.ecg")
        }
    }

    func copyAnonymizedRawArchiveToClipboard() {
        let result = rawArchive.exportAnonymizedJSON(
            deviceModel: ble.hardwareInfo.modelCode ?? "midr.watch.k65",
            firmwareVersion: ble.hardwareInfo.firmwareVersion
        )
        // 仅写入本机剪贴板并设置 10 分钟过期，避免健康档案通过通用剪贴板同步到其他设备
        UIPasteboard.general.setItems(
            [[UTType.plainText.identifier: result.json]],
            options: [
                .localOnly: true,
                .expirationDate: Date().addingTimeInterval(600)
            ]
        )
        haptic(.light)
        showToast(
            "已复制白名单脱敏 JSON（导出 \(result.exportedItemCount)/\(result.totalEntries) 份 · 含原样 \(result.includedRawCount) 份 · 10分钟过期）",
            icon: "lock.doc.fill"
        )
    }

    // MARK: - Auth Key & Lab

    func saveAuthKeyAndHandshake(_ hex: String) -> Bool {
        guard KeychainStore.saveAuthKey(hex) else {
            showToast("请输入有效的 32 位十六进制密钥", icon: "exclamationmark.triangle.fill")
            return false
        }
        appendLog(.info, "Auth Key 已安全写入本机 Keychain，立即发起 miwear-auth 双向握手")
        ble.startEncryptedHandshake(isAutoRecovery: false)
        showToast("密钥已保存，正在与手表建立加密会话…", icon: "key.fill")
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
            "=== GlacierWatch K65 v2.1 实机联调日志 ===",
            "设备: \(ble.connectedDeviceName) | 状态: \(ble.connectionPhase.title) | 加密就绪: \(ble.isAuthenticated)",
            "型号: \(ble.hardwareInfo.modelCode ?? "-") | 固件: \(ble.hardwareInfo.firmwareVersion ?? "-") | 充电: \(ble.hardwareInfo.isCharging) | 佩戴: \(ble.hardwareInfo.isWorn.map(String.init) ?? "-")",
            "厂商: \(ble.hardwareInfo.manufacturer ?? "-") | BLE栈: \(ble.hardwareInfo.bleStackRevision ?? "-") | HW: \(ble.hardwareInfo.hardwareRevision ?? "-")",
            "MAC: \(ble.hardwareInfo.macAddress ?? "-") | FDAB/0001: \(ble.hardwareInfo.wearSDPHex ?? "-") | FE95/0050: \(ble.hardwareInfo.miServiceVersionHex ?? "-")",
            "真表表盘数: \(ble.installedWatchfaces.count) | 就绪通道: \(ble.availableWriteChannels.map(\.shortLabel).joined(separator: ", "))",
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
        showToast("已复制完整协议与解密日志到剪贴板", icon: "doc.on.clipboard.fill")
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
