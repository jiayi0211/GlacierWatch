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
    /// 真实手表闹钟列表（不再预填虚假默认闹钟，连表自动经 (17,0) 拉取对齐）
    @Published var alarms: [WatchAlarm] = [] { didSet { persistAlarms() } }

    @Published var appNotificationRules: [NotificationAppRule] = NotificationAppRule.k65DefaultRules {
        didSet { persistAppRules() }
    }
    @Published var smsFilterRules: SMSFilterRules = SMSFilterRules.loadShared() {
        didSet { smsFilterRules.saveShared() }
    }

    @Published var stageMapping: SleepStageEnumMapping = SleepStageEnumMapping() { didSet { persistStageMapping() } }
    @Published var sleepNights: [SleepNightSummary] = []
    @Published var selectedSleepNightID: UUID? = nil
    @Published var showExperimentalSleepRefinement: Bool = false
    @Published var dailySnapshot: DailyHealthSnapshot = .empty()

    @Published var isSyncingBLE: Bool = false
    @Published var isSyncingHealthKit: Bool = false
    @Published var hasPendingHealthKitUpload: Bool = false
    @Published private(set) var isAlarmMutationPending: Bool = false
    @Published private var hasConfirmedWatchAlarms: Bool = false
    @Published private var alarmSyncTimedOutSessionEpoch: UInt64? = nil
    @Published var isFindingWatch: Bool = false

    /// 经 K65 v1.2.253 固件反汇编实证 (`0x00135284` / `[0x1007a428]`)：未注册 BLE `(17,0..5)` 回调槽；
    /// 仅当手表尚未返回任何真实 `(17,x)` 应答且当前固件为 `1.2.253` 或当前会话 `(17,x)` 请求无响应超时时为 `true`
    var isAlarmBLESyncUnsupportedOnFirmware: Bool {
        guard !hasConfirmedWatchAlarms else { return false }
        if let rawFW = ble.hardwareInfo.firmwareVersion {
            let normalized = rawFW.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if normalized == "1.2.253" || normalized == "v1.2.253" {
                return true
            }
        }
        if let timedOutEpoch = alarmSyncTimedOutSessionEpoch,
           timedOutEpoch == ble.activitySessionGeneration {
            return true
        }
        return false
    }
    @Published var healthDataSource: HealthDataSource = .emptyWaitingSync
    @Published var sleepSyncStatus: SleepSyncStatus = .idle
    /// 独立记录最近一次 0053 传输失败/中止原因（绝不因离线重算或跨午夜自动重算被抹除！）
    @Published var lastTransferFailureReason: String? = nil
    /// 最近一次 0053 清单发现的文件类型明细（便于在无睡眠卡片时直接诊断手表返回了哪些原始文件）
    @Published var lastTransferDiscoveredSummary: String? = nil
    @Published var lastSyncText: String = "点击「一键同步手表」拉取真机数据"
    @Published var logs: [BLELogEntry] = []
    @Published var refinedWatchReport: HealthSignalRefinementEngine.RefinedWatchReport? = nil

    var hasLiveWatchHealthData: Bool {
        healthDataSource == .watchBLELive
    }

    var hasRealWatchHealthData: Bool {
        healthDataSource == .watchBLELive || healthDataSource == .watchCached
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
    private var archiveReprocessTask: Task<(HealthSignalRefinementEngine.ArchiveProcessingOutput, [String: RawHealthArchive.ParseDiagnostic])?, Never>?
    private var autoSyncTask: Task<Void, Never>?
    private var reprocessGeneration: UInt64 = 0
    private var pendingAutoSyncGeneration: UInt64? = nil
    private var inFlightAutoSyncGeneration: UInt64? = nil
    private var completedAutoSyncGeneration: UInt64 = 0
    /// 按 `SyncReport.transferID` 严格去重，确保每份传输报告在多 waiter / 取消兜底 / 独立回调下有且仅有唯一一次收尾！
    private var claimedTransferIDs = Set<UInt64>()
    private let cacheWriteQueue = DispatchQueue(label: "com.glacierwatch.healthcache", qos: .utility)
    private var pendingCacheSnapshot: PersistedHealthCache? = nil
    private var cacheFlushScheduled: Bool = false
    private var activeNavCardID: UInt32 = 9527
    private var pendingWatchfaceSwitchIndex: Int? = nil
    private enum PendingAlarmOperation {
        case query
        case add(WatchAlarm)
        case update(WatchAlarm)
        case toggle(WatchAlarm)
        case delete(WatchAlarm)
    }

    private struct PendingAlarmRequest {
        let expectedSubtype: Int
        let expectedAlarmID: Int?
        let operation: PendingAlarmOperation
        let sessionEpoch: UInt64

        var isQuery: Bool {
            if case .query = operation { return true }
            return false
        }
    }

    private struct PendingHealthKitUploadPayload: Codable {
        let dayKey: String
        let snapshot: DailyHealthSnapshot
        let watchNights: [SleepNightSummary]
        let isLiveWatchData: Bool
        let queuedAt: Date
        var generation: UInt64
        var syncVersion: Int

        enum CodingKeys: String, CodingKey {
            case dayKey, snapshot, watchNights, isLiveWatchData, queuedAt, generation, syncVersion
        }

        init(
            dayKey: String,
            snapshot: DailyHealthSnapshot,
            watchNights: [SleepNightSummary],
            isLiveWatchData: Bool,
            queuedAt: Date,
            generation: UInt64,
            syncVersion: Int
        ) {
            self.dayKey = dayKey
            self.snapshot = snapshot
            self.watchNights = watchNights
            self.isLiveWatchData = isLiveWatchData
            self.queuedAt = queuedAt
            self.generation = generation
            self.syncVersion = syncVersion
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            dayKey = try c.decode(String.self, forKey: .dayKey)
            snapshot = try c.decode(DailyHealthSnapshot.self, forKey: .snapshot)
            watchNights = try c.decode([SleepNightSummary].self, forKey: .watchNights)
            isLiveWatchData = try c.decode(Bool.self, forKey: .isLiveWatchData)
            queuedAt = try c.decode(Date.self, forKey: .queuedAt)
            generation = try c.decode(UInt64.self, forKey: .generation)
            syncVersion = try c.decodeIfPresent(Int.self, forKey: .syncVersion) ?? max(1, Int(queuedAt.timeIntervalSince1970))
        }
    }

    private var lastSuccessful0053SyncAt: Date? = nil
    private var lastQuietSyncAttemptAt: Date? = nil
    private var healthKitUploadRequestedGeneration: UInt64 = 0
    private var healthKitUploadCompletedGeneration: UInt64 = 0
    private var lastAssignedHealthKitSyncVersion: Int = 0
    private var lastUploadedSleepSyncVersionByKey: [String: Int] = [:]
    private var pendingHealthKitUploadQueue: [PendingHealthKitUploadPayload] = []
    #if !FREE_SIGN_NO_HEALTHKIT
    private var pendingUnlockDrainRequested: Bool = false
    private var pendingHealthKitQueueLoadDeferred: Bool = false
    #endif
    private var pendingAlarmRequest: PendingAlarmRequest? = nil
    private var alarmAckTimeoutTask: Task<Void, Never>? = nil
    private var ambiguousAlarmWriteSessionEpoch: UInt64? = nil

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
        static let pendingHKUpload = "glacierwatch.hk.pendingUpload"
        static let uploadedSleepSyncVersions = "glacierwatch.hk.uploadedSleepSyncVersions"
        static let last0053SyncAt = "glacierwatch.ble.last0053SyncAt"
        static let alarmsSyncedFromWatch = "glacierwatch.alarms.syncedFromWatch"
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
                if self.healthDataSource == .watchBLELive {
                    self.healthDataSource = .watchCached
                }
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

        ble.onActivityFrameAborted = { [weak self] reason in
            Task { @MainActor in
                self?.activityTransfer.handleL1FrameAborted(reason: reason)
            }
        }

        ble.onActivityChannelReadyChanged = { [weak self] ready in
            guard ready else { return }
            Task { @MainActor in
                self?.retryPendingAutoSyncIfNeeded()
            }
        }

        ble.onRehandshakeStarted = { [weak self] reason in
            Task { @MainActor in
                self?.activityTransfer.cancel(reason: "加密会话重握手：\(reason)")
            }
        }

        ble.onAuthenticated = { [weak self] in
            Task { @MainActor in
                self?.scheduleAutoSyncAfterAuthentication()
            }
        }

        ble.onCommandDeliveryFailed = { [weak self] cmd, reason in
            Task { @MainActor in
                guard let self else { return }
                self.appendLog(.warn, "[BLE投递失败] \(cmd.summary)：\(reason)")
                if cmd.firmwareSymbol.hasPrefix("Clock."), let req = self.pendingAlarmRequest {
                    let failedSymbolMatches: Bool = {
                        switch req.expectedSubtype {
                        case 0: return cmd.firmwareSymbol == "Clock.GET_CLOCK"
                        case 1: return cmd.firmwareSymbol == "Clock.ADD_CLOCK"
                        case 2: return cmd.firmwareSymbol == "Clock.UPDATE_CLOCK"
                        case 4: return cmd.firmwareSymbol == "Clock.DELETE_CLOCK"
                        case 5: return cmd.firmwareSymbol == "Clock.ENABLE_CLOCK"
                        default: return false
                        }
                    }()
                    if failedSymbolMatches {
                        if !req.isQuery {
                            self.ambiguousAlarmWriteSessionEpoch = req.sessionEpoch
                            if self.hasConfirmedWatchAlarms {
                                self.ble.sendCommand(XiaomiWearProtocol.buildAlarmsQuery())
                            }
                        }
                        self.cancelPendingAlarmRequest()
                        self.showToast(
                            req.isQuery
                                ? "手表闹钟查询未送达，请重试"
                                : "上次闹钟写入超时或未送达，为防延迟应答串扰，请重新连接手表后再修改闹钟",
                            icon: "exclamationmark.triangle.fill"
                        )
                    }
                }
            }
        }

        ble.$connectionPhase
            .receive(on: DispatchQueue.main)
            .sink { [weak self] phase in
                guard let self else { return }
                if !phase.isEncryptedReady && self.pendingAlarmRequest != nil {
                    self.cancelPendingAlarmRequest()
                }
                if phase == .disconnected || phase == .demoPreview {
                    self.hasConfirmedWatchAlarms = false
                    self.alarmSyncTimedOutSessionEpoch = nil
                    self.ambiguousAlarmWriteSessionEpoch = nil
                }
            }
            .store(in: &cancellables)

        // P0-2 修复：监听跨午夜、前后台切换与锁屏解锁事件——后台省电停 1Hz 实时流，前台无感补拉 0053，解锁自动补传 Apple 健康！
        // 冷后台唤醒（如 CoreBluetooth 后台恢复）不会收到 didEnterBackgroundNotification，初始化时直接同步后台省电态
        if UIApplication.shared.applicationState == .background {
            ble.setRealtimeStreamPausedForBackground(true)
        }
        NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.handleDayBoundaryCheck() }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.handleDayBoundaryCheck()
                self.ble.setRealtimeStreamPausedForBackground(false)
                self.healthKit.refreshWriteAuthorizationStatus()
                Task { @MainActor [weak self] in
                    await self?.handleAppBecameForeground()
                }
            }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.ble.setRealtimeStreamPausedForBackground(false)
                self.healthKit.refreshWriteAuthorizationStatus()
                Task { @MainActor [weak self] in
                    await self?.flushPendingHealthKitUploadIfNeeded()
                }
            }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.healthKit.refreshWriteAuthorizationStatus()
                Task { @MainActor [weak self] in
                    await self?.flushPendingHealthKitUploadIfNeeded()
                }
            }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.flushPendingHealthCacheNow()
                self.ble.setRealtimeStreamPausedForBackground(true)
            }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.flushPendingHealthCacheNow() }
            .store(in: &cancellables)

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
                // 按 transferID 原子认领唯一收尾权：已被 syncAsync 认领则直接跳过，未认领（独立 startSync 或 waiter 全取消）则由此兜底完成！
                guard self.claimTransferFinalization(report.transferID) else { return }
                if report.isPartialFailure {
                    self.lastTransferFailureReason = "0053 拉取部分失败（未取得 \(report.skippedOrFailedFiles.count) / 列表失败 \(report.listFailures) / 落盘失败 \(report.storageFailures)）"
                } else if self.ble.connectionPhase.isEncryptedReady {
                    self.lastTransferFailureReason = nil
                }
                // R2-07 修复：与等待返回路径共享同一严格成功门禁（报告代际匹配 + 当前代际匹配 + 非部分失败 + 加密就绪）
                if let reportGen = report.sessionGeneration {
                    _ = self.recordSuccessfulTransferCompletionIfEligible(report: report, expectedGen: reportGen)
                }
                await self.reprocessRawHealthArchiveAsync(
                    announceToast: report.savedFiles > 0,
                    transferReport: report
                )
                if !report.isPartialFailure {
                    await self.autoUploadWatchDataToAppleHealthIfAuthorized()
                }
                // R2-07 修复：仅当存在更新代际的 pending（绝非本次刚失败的同一代际）时才推进补评估，彻底杜绝失败自循环！
                if let nextPending = self.pendingAutoSyncGeneration, nextPending != report.sessionGeneration {
                    self.retryPendingAutoSyncIfNeeded()
                }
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
        let now = Date()
        let nowStr = Self.shortTimeFormatter.string(from: now)
        switch event {
        case .authConfirmed:
            // P0-01 修复：绝不在握手成功但尚未收到真实健康数据前把 healthDataSource 标为 .watchBLELive
            lastSyncText = "加密直连就绪 \(nowStr) · 正在同步手表数据…"
            showToast("Redmi Watch 2 加密握手成功，正在同步健康数据", icon: "checkmark.shield.fill")

        case .battery(let level, let isCharging):
            var snap = dailySnapshot
            _ = snap.rollOverDayIfNeeded(now: now)
            snap.batteryPercent = max(0, min(100, level))
            snap.hasRealBatteryTelemetry = true
            snap.estimatedDaysRemaining = max(1, Int((Double(snap.batteryPercent) / 100.0 * 11.0).rounded()))
            dailySnapshot = snap
            persistHealthCache()
            let chargeTag = (isCharging ?? ble.hardwareInfo.isCharging) ? " · 充电中" : ""
            if !hasLiveWatchHealthData {
                lastSyncText = "手表已连 \(nowStr) · 电量 \(snap.batteryPercent)%\(chargeTag)"
            }

        case .basicDeviceState(let isCharging, let batteryLevel, _, _):
            if let lvl = batteryLevel, lvl > 0 && lvl <= 100 {
                var snap = dailySnapshot
                _ = snap.rollOverDayIfNeeded(now: now)
                snap.batteryPercent = lvl
                snap.hasRealBatteryTelemetry = true
                snap.estimatedDaysRemaining = max(1, Int((Double(lvl) / 100.0 * 11.0).rounded()))
                dailySnapshot = snap
                persistHealthCache()
            }
            let chargeTag = isCharging ? " · 充电中" : ""
            if !hasLiveWatchHealthData && dailySnapshot.hasRealBatteryTelemetry {
                lastSyncText = "手表已连 \(nowStr) · 电量 \(dailySnapshot.batteryPercent)%\(chargeTag)"
            }

        case .deviceInfo(_, let firmware, let model):
            if !firmware.isEmpty && !hasLiveWatchHealthData {
                lastSyncText = "手表已连 \(nowStr) · \(model.isEmpty ? "K65" : model) v\(firmware)"
            }

        case .realTimeStats(let steps, let calories, let heartRate, let standingHours, let distanceMeters, let isWorkoutScope):
            var snap = dailySnapshot
            _ = snap.rollOverDayIfNeeded(now: now)
            var receivedHealthMetric = false

            if let heartRate, heartRate > 25 && heartRate < 240 {
                snap.currentHeartRate = heartRate
                snap.currentHeartRateMeasuredAt = now
                snap.hasRealHeartRate = true
                receivedHealthMetric = true
                snap.timedHeartRateHistory = Self.mergeTimedHeartRateHistory(
                    existing: snap.timedHeartRateHistory,
                    incoming: [TimedHeartRatePoint(timestamp: now, bpm: heartRate)]
                )
                snap.heartRateHistory = snap.timedHeartRateHistory.map(\.bpm)
            }

            // P1-16 修复：(8,50) 单次运动实时包绝不覆盖全日步数/卡路里/距离/站立；每个指标独立记录手表来源与时间戳
            if !isWorkoutScope {
                if let steps, steps >= 0 {
                    snap.todaySteps = steps
                    snap.hasRealSteps = true
                    snap.stepsMeasuredAt = now
                    receivedHealthMetric = true
                    if !snap.hasRealDistance && distanceMeters == nil {
                        snap.distanceKm = (Double(steps) * 0.00072 * 10.0).rounded() / 10.0
                    }
                }
                if let distM = distanceMeters, distM >= 0 {
                    snap.distanceKm = (Double(distM) / 1000.0 * 10.0).rounded() / 10.0
                    snap.hasRealDistance = true
                    snap.distanceMeasuredAt = now
                    receivedHealthMetric = true
                }
                if let calories, calories >= 0 {
                    snap.activeCalories = calories
                    snap.hasWatchCalories = true
                    snap.caloriesMeasuredAt = now
                    receivedHealthMetric = true
                }
                if let standingHours, standingHours >= 0 {
                    snap.standHours = standingHours
                    snap.hasWatchStandHours = true
                    snap.standHoursMeasuredAt = now
                    receivedHealthMetric = true
                }
            }

            if receivedHealthMetric {
                snap.lastWatchMetricSyncAt = now
                dailySnapshot = snap
                healthDataSource = .watchBLELive
                let hrPart = snap.hasRealHeartRate ? " · 心率 \(snap.currentHeartRate)" : ""
                let stepPart = snap.hasRealSteps ? "\(snap.todaySteps) 步" : "实时体征"
                lastSyncText = "手表实时 \(nowStr) · \(stepPart)\(hrPart)"
                persistHealthCache()
            }

        case .activityFileList(let subtype, let ids, let status, let isMalformed):
            activityTransfer.handleFileListResponse(subtype: subtype, ids: ids, status: status, isMalformed: isMalformed)

        case .activityFileRequestAck(let status):
            activityTransfer.handleFileRequestAck(status: status)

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
            hasConfirmedWatchAlarms = true
            alarmSyncTimedOutSessionEpoch = nil
            let wasQueryPending = (pendingAlarmRequest?.isQuery == true)
            if wasQueryPending {
                cancelPendingAlarmRequest()
            }
            UserDefaults.standard.set(true, forKey: DefaultsKey.alarmsSyncedFromWatch)
            self.alarms = watchAlarms
            appendLog(.rx, "已同步真表闹钟列表（共 \(watchAlarms.count) 个）")
            if wasQueryPending {
                showToast("已同步手表闹钟（共 \(watchAlarms.count) 个）", icon: "alarm.fill")
            }

        case .alarmActionAck(let subtype, let ackId, let status):
            let currentEpoch = ble.activitySessionGeneration
            let pending = pendingAlarmRequest
            let isMatchedPending: Bool = {
                guard let req = pending,
                      !req.isQuery,
                      req.sessionEpoch == currentEpoch,
                      req.expectedSubtype == subtype else { return false }
                if let expectedID = req.expectedAlarmID, expectedID > 0,
                   let returnedID = ackId, returnedID > 0,
                   returnedID != expectedID {
                    return false
                }
                return true
            }()

            if isMatchedPending, let req = pending {
                cancelPendingAlarmRequest()
                if let st = status, st != 0 {
                    showToast("手表闹钟写入返回错误 (code=\(st))", icon: "exclamationmark.triangle.fill")
                    ble.sendCommand(XiaomiWearProtocol.buildAlarmsQuery())
                } else {
                    hasConfirmedWatchAlarms = true
                    alarmSyncTimedOutSessionEpoch = nil
                    UserDefaults.standard.set(true, forKey: DefaultsKey.alarmsSyncedFromWatch)
                    switch req.operation {
                    case .add(var item):
                        if let realID = ackId, realID > 0 {
                            item.firmwareIndex = realID
                            alarms.append(item)
                            showToast("新闹钟 \(item.formattedTime) 已写入 Redmi Watch 2", icon: "alarm.fill")
                            ble.sendCommand(XiaomiWearProtocol.buildAlarmsQuery())
                        } else {
                            // ADD ACK 未携带真实闹钟 ID 时，绝不插入猜测 ID；立即进入受控 (17,0) 查询等待手表权威 ID！
                            beginPendingAlarmRequest(
                                expectedSubtype: 0,
                                expectedAlarmID: nil,
                                operation: .query,
                                frame: XiaomiWearProtocol.buildAlarmsQuery(),
                                pendingToast: "新闹钟已写入，正在同步手表分配的闹钟 ID…"
                            )
                        }
                    case .update(let updated):
                        if let idx = alarms.firstIndex(where: { $0.id == updated.id || (updated.firmwareIndex > 0 && $0.firmwareIndex == updated.firmwareIndex) }) {
                            alarms[idx] = updated
                        }
                        showToast("闹钟 \(updated.formattedTime) 修改已同步手表", icon: "alarm.fill")
                        ble.sendCommand(XiaomiWearProtocol.buildAlarmsQuery())
                    case .toggle(let updated):
                        if let idx = alarms.firstIndex(where: { $0.id == updated.id || (updated.firmwareIndex > 0 && $0.firmwareIndex == updated.firmwareIndex) }) {
                            alarms[idx] = updated
                        }
                        showToast("闹钟 \(updated.formattedTime) \(updated.isEnabled ? "已开启" : "已关闭")", icon: "alarm.fill")
                        ble.sendCommand(XiaomiWearProtocol.buildAlarmsQuery())
                    case .delete(let removed):
                        alarms.removeAll { $0.id == removed.id || (removed.firmwareIndex > 0 && $0.firmwareIndex == removed.firmwareIndex) }
                        showToast("已从手表移除闹钟 \(removed.formattedTime)", icon: "trash.fill")
                        ble.sendCommand(XiaomiWearProtocol.buildAlarmsQuery())
                    case .query:
                        break
                    }
                }
            } else {
                // 未匹配或迟到 ACK：绝不套用至其他请求或修改本地列表，仅发起 (17,0) 核对真表权威状态
                if let st = status, st != 0 {
                    appendLog(.warn, "[闹钟 17,\(subtype)] 收到未匹配错误响应 (code=\(st), ackId=\(ackId.map(String.init) ?? "-"))，发起 (17,0) 列表核对")
                } else {
                    hasConfirmedWatchAlarms = true
                    alarmSyncTimedOutSessionEpoch = nil
                    appendLog(.info, "[闹钟 17,\(subtype)] 收到迟到或未匹配确认 (ackId=\(ackId.map(String.init) ?? "-"))，发起 (17,0) 列表核对")
                }
                ble.sendCommand(XiaomiWearProtocol.buildAlarmsQuery())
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

    /// 当前选中的手表睡眠记录（严格仅显示手表直拉数据，绝不回读 Apple 健康或回退演示假数据！）
    var activeSleepNight: SleepNightSummary? {
        let watchOnly = sleepNights.filter { $0.source == .watchOriginal || $0.source == .watchRefined }
        if let selectedID = selectedSleepNightID,
           let selected = watchOnly.first(where: { $0.id == selectedID }) {
            return selected
        }
        return watchOnly.first(where: { !$0.isNap })
            ?? watchOnly.first
    }

    func selectSleepNight(_ night: SleepNightSummary) {
        haptic(.light)
        selectedSleepNightID = night.id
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

    /// 跨午夜或回到前台时主动滚动自然日，防止持续开屏下昨日累计值滞留到今日
    private func handleDayBoundaryCheck() {
        var snap = dailySnapshot
        if snap.rollOverDayIfNeeded(now: Date()) {
            dailySnapshot = snap
            lastSyncText = "新的一天已清零 · 等待同步手表"
            persistHealthCache()
            if !rawArchive.entries.isEmpty {
                reprocessRawHealthArchive(announceToast: false)
            }
        }
    }

    /// 加密握手完成后记录待同步代际，并尝试启动增量 0053 自动同步（区分 pending / inFlight / completed，绝不永久漏同步！）
    private func scheduleAutoSyncAfterAuthentication() {
        let gen = ble.activitySessionGeneration
        guard gen != completedAutoSyncGeneration && gen != inFlightAutoSyncGeneration else { return }
        pendingAutoSyncGeneration = gen
        retryPendingAutoSyncIfNeeded()
    }

    /// 严格按 `transferID` 认领唯一收尾权（`@MainActor` 同步执行，单调无淘汰保留，进程全生命周期内确保每个 transferID 至多认领一次）
    private func claimTransferFinalization(_ transferID: UInt64) -> Bool {
        claimedTransferIDs.insert(transferID).inserted
    }

    /// 统一 0053 同步完成门禁：仅当报告代际与预期/当前会话代际严格一致、非部分失败且会话仍加密就绪时才消费 pending 代际
    @discardableResult
    private func recordSuccessfulTransferCompletionIfEligible(
        report: XiaomiActivityTransferCoordinator.SyncReport,
        expectedGen: UInt64
    ) -> Bool {
        guard let reportGen = report.sessionGeneration,
              reportGen == expectedGen,
              reportGen == ble.activitySessionGeneration,
              !report.isPartialFailure,
              ble.connectionPhase.isEncryptedReady else {
            return false
        }
        completedAutoSyncGeneration = reportGen
        if pendingAutoSyncGeneration == reportGen {
            pendingAutoSyncGeneration = nil
        }
        let now = Date()
        lastSuccessful0053SyncAt = now
        UserDefaults.standard.set(now.timeIntervalSince1970, forKey: DefaultsKey.last0053SyncAt)
        return true
    }

    /// 回到前台时的无感维护：优先补传锁屏期间入队的 Apple 健康数据，若距离上次 0053 同步超过节流窗口则静默拉取最新手表文件与闹钟
    private func handleAppBecameForeground() async {
        await flushPendingHealthKitUploadIfNeeded()

        guard ble.connectionPhase.isEncryptedReady,
              ble.isActivityChannelReady,
              !isSyncingBLE,
              !activityTransfer.phase.isRunning else {
            return
        }

        let now = Date()
        if let lastAttempt = lastQuietSyncAttemptAt, now.timeIntervalSince(lastAttempt) < 90 {
            return
        }

        let elapsed = lastSuccessful0053SyncAt.map { now.timeIntervalSince($0) } ?? .infinity
        let hour = Calendar.current.component(.hour, from: now)
        let hasTodayWatchSleep = sleepNights.contains { night in
            (night.source == .watchOriginal || night.source == .watchRefined)
                && !night.isNap
                && Calendar.current.isDate(night.wakeTime, inSameDayAs: now)
        }
        let isMorningCatchWindow = (5...13).contains(hour) && !hasTodayWatchSleep && elapsed >= 180
        guard elapsed >= 15 * 60 || isMorningCatchWindow else {
            return
        }

        lastQuietSyncAttemptAt = now
        appendLog(.info, isMorningCatchWindow ? "[前台无感同步] 晨间睡眠未入库，自动增量拉取手表 0053 档案与闹钟" : "[前台无感同步] 距上次 0053 同步已满 15 分钟，自动刷新手表档案")
        ble.enqueueCommands([
            XiaomiWearProtocol.buildBatteryQuery(),
            XiaomiWearProtocol.buildAlarmsQuery()
        ])
        activityTransfer.startSync(
            archive: rawArchive,
            deviceModel: ble.hardwareInfo.modelCode ?? "midr.watch.k65",
            firmwareVersion: ble.hardwareInfo.firmwareVersion,
            sessionGeneration: ble.activitySessionGeneration,
            pauseRealtimeStream: true
        )
    }

    private func retryPendingAutoSyncIfNeeded() {
        guard let gen = pendingAutoSyncGeneration else { return }
        guard ble.connectionPhase.isEncryptedReady,
              ble.activitySessionGeneration == gen else {
            return
        }
        // R2-07 修复：仅在确定已完成时消费 pending；正在执行中时绝不提前清零 pending！
        if gen == completedAutoSyncGeneration {
            pendingAutoSyncGeneration = nil
            return
        }
        guard gen != inFlightAutoSyncGeneration else { return }
        guard !isSyncingBLE && !activityTransfer.phase.isRunning else {
            // 手动同步或已有传输正在进行：保留 pendingAutoSyncGeneration，待其结束后自动补评估
            return
        }

        inFlightAutoSyncGeneration = gen
        autoSyncTask?.cancel()
        autoSyncTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.inFlightAutoSyncGeneration == gen {
                    self.inFlightAutoSyncGeneration = nil
                }
                // R2-07 修复：若在旧任务退出/取消期间产生了更新代际的 pending，在释放 inFlight 后立即推进补评估（绝不自循环重试同一失败代际）
                if let nextPending = self.pendingAutoSyncGeneration, nextPending != gen {
                    self.retryPendingAutoSyncIfNeeded()
                }
            }

            let ready = await self.waitForActivityChannelReady(timeoutSeconds: 3.0)
            guard !Task.isCancelled,
                  self.ble.connectionPhase.isEncryptedReady,
                  self.ble.activitySessionGeneration == gen,
                  !self.isSyncingBLE,
                  !self.activityTransfer.phase.isRunning else {
                return
            }
            guard ready else {
                // 保留 pendingAutoSyncGeneration，待 onActivityChannelReadyChanged(true) 时自动补拉！
                self.appendLog(.warn, "[自动同步] 0053 通知通道暂未就绪，将在通道就绪回调后自动补拉")
                return
            }

            self.sleepSyncStatus = .syncing(detail: "加密会话已就绪，正在自动同步手表睡眠与健康文件…")
            let report = await self.activityTransfer.syncAsync(
                archive: self.rawArchive,
                deviceModel: self.ble.hardwareInfo.modelCode ?? "midr.watch.k65",
                firmwareVersion: self.ble.hardwareInfo.firmwareVersion,
                sessionGeneration: gen,
                pauseRealtimeStream: true
            )
            guard !Task.isCancelled else { return }
            if let report {
                guard self.claimTransferFinalization(report.transferID) else { return }
                if report.isPartialFailure {
                    self.lastTransferFailureReason = "自动 0053 拉取部分失败（未取得 \(report.skippedOrFailedFiles.count) / 列表失败 \(report.listFailures) / 落盘失败 \(report.storageFailures)）"
                } else if self.ble.connectionPhase.isEncryptedReady {
                    self.lastTransferFailureReason = nil
                }
                // R2-07 修复：仅严格满足成功门禁时才消费 pendingAutoSyncGeneration（部分失败或代际变更绝不提前消费！）
                _ = self.recordSuccessfulTransferCompletionIfEligible(report: report, expectedGen: gen)
                await self.reprocessRawHealthArchiveAsync(
                    announceToast: false,
                    transferReport: report,
                    transferWasAborted: false
                )
                if !report.isPartialFailure {
                    await self.autoUploadWatchDataToAppleHealthIfAuthorized()
                }
            } else {
                self.lastTransferFailureReason = "自动 0053 同步被中断或断开"
                self.sleepSyncStatus = .failed(reason: "自动 0053 同步被中断或断开")
            }
        }
    }

    private func waitForEncryptedReady(timeoutSeconds: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while !Task.isCancelled && Date() < deadline {
            if ble.connectionPhase.isEncryptedReady { return true }
            if ble.connectionPhase == .disconnected || ble.connectionPhase == .demoPreview { return false }
            do {
                try await Task.sleep(nanoseconds: 150_000_000)
            } catch {
                return false
            }
        }
        return !Task.isCancelled && ble.connectionPhase.isEncryptedReady
    }

    private func waitForActivityChannelReady(timeoutSeconds: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while !Task.isCancelled && Date() < deadline {
            if ble.isActivityChannelReady { return true }
            if !ble.connectionPhase.isLiveConnected { return false }
            do {
                try await Task.sleep(nanoseconds: 100_000_000)
            } catch {
                return false
            }
        }
        return !Task.isCancelled && ble.isActivityChannelReady
    }

    /// 零二次确认一键全量同步手表数据：真正串联「直连 -> 强制打破冲突暂停重握手 -> 0053 通道就绪 -> 原始健康与睡眠文件拉取 -> 后台精算 -> 诚实报告」
    func syncAllFromWatchAsync() async {
        guard !isSyncingBLE else { return }
        haptic(.medium)
        isSyncingBLE = true
        autoSyncTask?.cancel()
        defer {
            isSyncingBLE = false
            retryPendingAutoSyncIfNeeded()
        }

        if dailySnapshot.rollOverDayIfNeeded() {
            persistHealthCache()
        }

        // 1) 若当前尚未连接蓝牙，先从 iOS 系统共享 GATT 池同步取回已连 K65 并发起直连
        if !ble.connectionPhase.isLiveConnected {
            let systemConnected = ble.retrieveSystemConnectedWatches(autoConnectIfKeyPresent: false)
            if let target = systemConnected.first(where: { $0.isSystemConnected || $0.isK65Matched })
                ?? ble.discoveredDevices.first(where: { $0.isSystemConnected || $0.isK65Matched }) {
                ble.connect(deviceID: target.id)
            }
        }

        // 2) R2-05 修复：若因冲突暂停、未加密、或握手已陈旧滞留，由用户手动同步显式重置并重建加密会话！
        let hasKey = KeychainStore.loadAuthKey() != nil
        if hasKey && ble.connectionPhase.isLiveConnected && (!ble.connectionPhase.isEncryptedReady || ble.sessionContentionWarning != nil) {
            if !ble.isFreshHandshakeInProgress || ble.sessionContentionWarning != nil {
                ble.forceManualRehandshake()
            }
        }

        var encryptedReady = ble.connectionPhase.isEncryptedReady
        if !encryptedReady && (ble.connectionPhase.isLiveConnected || ble.connectionPhase == .connecting) {
            lastSyncText = "正在建立加密会话…"
            encryptedReady = await waitForEncryptedReady(timeoutSeconds: 8.0)
        }

        var transferReport: XiaomiActivityTransferCoordinator.SyncReport? = nil
        var transferWasAborted = false
        var channelReady = false

        if encryptedReady {
            // 3) 刷新设备系统信息与实时流
            let syncSuite: [K65CommandFrame] = [
                XiaomiWearProtocol.buildBatteryQuery(),
                XiaomiWearProtocol.buildDeviceInfoQuery(),
                XiaomiWearProtocol.buildWatchfaceListQuery(),
                XiaomiWearProtocol.buildAlarmsQuery(),
                XiaomiWearProtocol.buildQuietModeQuery(),
                XiaomiWearProtocol.buildCurrentTimeSync()
            ]
            ble.enqueueCommands(syncSuite)
            ble.requestRealtimeStreamEnabled(true)

            // 4) 等待 0053 通知通道订阅就绪，再真正 await 完整 0053 原始健康与睡眠文件传输
            sleepSyncStatus = .syncing(detail: "正在等待 0053 原始健康通道就绪…")
            channelReady = await waitForActivityChannelReady(timeoutSeconds: 3.0)
            if channelReady {
                let gen = ble.activitySessionGeneration
                sleepSyncStatus = .syncing(detail: "正在拉取手表睡眠与原始健康文件…")
                transferReport = await activityTransfer.syncAsync(
                    archive: rawArchive,
                    deviceModel: ble.hardwareInfo.modelCode ?? "midr.watch.k65",
                    firmwareVersion: ble.hardwareInfo.firmwareVersion,
                    sessionGeneration: gen,
                    pauseRealtimeStream: true
                )
                guard !Task.isCancelled else { return }
                if let report = transferReport {
                    if claimTransferFinalization(report.transferID) {
                        _ = recordSuccessfulTransferCompletionIfEligible(report: report, expectedGen: gen)
                        await reprocessRawHealthArchiveAsync(
                            announceToast: false,
                            transferReport: report,
                            transferWasAborted: false
                        )
                    }
                } else {
                    transferWasAborted = true
                    await reprocessRawHealthArchiveAsync(
                        announceToast: false,
                        transferReport: nil,
                        transferWasAborted: true
                    )
                }
            } else {
                sleepSyncStatus = .failed(reason: "手表 0053 健康通道未就绪（请稍候重试或检查小米运动健康并发占用）")
                appendLog(.warn, "[全量同步] 0053 通知通道在 3 秒内未就绪，跳过文件拉取")
            }
        }

        // 严格单向数据流：界面仅显示手表读取数据；仅当本次 0053 同步完整无部分失败且会话仍加密就绪时自动单向上传至 Apple 健康
        if encryptedReady && ble.connectionPhase.isEncryptedReady && channelReady && !transferWasAborted,
           let tr = transferReport, !tr.isPartialFailure {
            await autoUploadWatchDataToAppleHealthIfAuthorized()
        }

        // P1-12 修复：完成前重新核验会话连通性、传输中止及部分失败，绝不用旧缓存掩盖本次失败！
        let nowStr = Self.shortTimeFormatter.string(from: Date())
        let stillEncrypted = ble.connectionPhase.isEncryptedReady

        if encryptedReady {
            let batPart = dailySnapshot.hasRealBatteryTelemetry ? "电量 \(dailySnapshot.batteryPercent)%" : "电量--"
            let stepPart = dailySnapshot.hasRealSteps ? "\(dailySnapshot.todaySteps) 步" : "步数待更新"

            if !stillEncrypted || transferWasAborted {
                let reason = !stillEncrypted ? "同步期间手表连接中断" : "0053 文件同步被取消或中止"
                lastTransferFailureReason = reason
                sleepSyncStatus = .failed(reason: reason)
                lastSyncText = "同步中断 \(nowStr) · \(reason)"
                showToast("同步未完成：\(reason)", icon: "exclamationmark.triangle.fill")
            } else if !channelReady {
                lastTransferFailureReason = "0053 原始健康通道未就绪"
                lastSyncText = "部分同步 \(nowStr) · \(batPart) · 0053 未就绪"
                showToast("设备已连，但 0053 健康通道未就绪，睡眠文件未拉取", icon: "exclamationmark.triangle.fill")
            } else if let tr = transferReport, tr.isPartialFailure {
                let detail = "未取得 \(tr.skippedOrFailedFiles.count) / 列表失败 \(tr.listFailures) / 落盘失败 \(tr.storageFailures)"
                lastTransferFailureReason = detail
                lastSyncText = "部分同步异常 \(nowStr) · \(detail)"
                showToast("手表文件部分同步失败（\(detail)），请靠近手表重试", icon: "exclamationmark.triangle.fill")
            } else {
                lastTransferFailureReason = nil
                let sleepPart: String
                if let night = activeSleepNight {
                    sleepPart = night.isBedWindowOnly ? "就寝\(night.compactDuration)" : "睡眠 \(night.compactDuration)"
                } else if case .unsupportedFormat(let vers) = sleepSyncStatus {
                    sleepPart = "睡眠格式待适配(\(vers.joined(separator: ",")))"
                } else {
                    sleepPart = "手表暂无新睡眠文件"
                }
                lastSyncText = "同步完成 \(nowStr) · \(batPart) · \(stepPart) · \(sleepPart)"
                showToast(
                    "同步完成：\(batPart) · \(stepPart) · \(sleepPart)",
                    icon: activeSleepNight != nil ? "arrow.triangle.2.circlepath.circle.fill" : "exclamationmark.circle.fill"
                )
            }
        } else if let contention = ble.sessionContentionWarning {
            lastSyncText = "同步受阻 \(nowStr) · 会话冲突"
            showToast(contention, icon: "exclamationmark.triangle.fill")
        } else if ble.connectionPhase == .connecting || ble.connectionPhase == .authenticating {
            lastSyncText = "仍在等待手表握手 \(nowStr)"
            showToast("手表加密握手超时，请靠近手表或关闭小米运动健康后重试", icon: "dot.radiowaves.left.and.right")
        } else if !hasKey {
            showToast("请先点右上角「蓝牙配对」填入 32 位 Auth Key", icon: "key.fill")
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
        // 已移除 K65 v1.2.253 拒收 (err 1) 的 (2,15) buildDNDSyncWithPhone
        ble.enqueueCommands([
            XiaomiWearProtocol.buildQuietMode(enabled: target),
            XiaomiWearProtocol.buildQuietModeQuery()
        ])
        if ble.hardwareInfo.firmwareVersion == "1.2.253" {
            appendLog(.info, "[固件提示] K65 v1.2.253 BLE 勿扰回调未注册，如手表未联动请在表端下滑控制中心切换")
        }
        showToast(target ? "已下发手表勿扰开启" : "已下发手表勿扰关闭", icon: "moon.fill")
    }

    func toggleWristRaise() {
        haptic(.light)
        settings.wristRaiseEnabled.toggle()
        ble.sendCommand(XiaomiWearProtocol.buildWristScreen(enabled: settings.wristRaiseEnabled))
        showToast(settings.wristRaiseEnabled ? "抬腕亮屏已开启" : "抬腕亮屏已关闭", icon: "hand.raised.fill")
    }

    func selectSideButton(_ shortcut: SideButtonShortcut) {
        haptic(.light)
        guard shortcut == .workout else {
            appendLog(.info, "[固件限制] K65 v1.2.253 侧键仅支持运动列表 (type=2,sub=16)，已跳过写入不支持的「\(shortcut.rawValue)」")
            showToast("K65 v1.2.253 侧键仅支持设为「户外运动」列表", icon: "exclamationmark.circle")
            return
        }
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
            if ble.hardwareInfo.firmwareVersion == "1.2.253" {
                appendLog(.info, "[固件提示] K65 v1.2.253 日历同步 (12,1) 为固件空实现，已按标准协议下发")
            }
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
            var frames: [K65CommandFrame] = []
            frames.append(contentsOf: XiaomiWearProtocol.buildDismissWatchNavigationPair(id: 9602))
            frames.append(contentsOf: XiaomiWearProtocol.buildDirectWatchNavigationPair(
                id: 9602,
                title: "GlacierWatch 加密直推测试",
                body: "手表震动与自动亮屏已就绪（手机零弹窗打扰）",
                appName: "GlacierWatch"
            ))
            ble.enqueueCommands(frames)
            showToast("已加密直推测试卡片至手表", icon: "applewatch.radiowaves.left.and.right")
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
            var frames: [K65CommandFrame] = []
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

    // MARK: - Alarms (Real Watch Bidirectional Sync: 17,0 / 17,1 / 17,2 / 17,4 / 17,5 — ACK-Confirmed Only)

    private func cancelPendingAlarmRequest() {
        alarmAckTimeoutTask?.cancel()
        alarmAckTimeoutTask = nil
        pendingAlarmRequest = nil
        isAlarmMutationPending = false
    }

    private func beginPendingAlarmRequest(
        expectedSubtype: Int,
        expectedAlarmID: Int?,
        operation: PendingAlarmOperation,
        frame: K65CommandFrame,
        pendingToast: String
    ) {
        cancelPendingAlarmRequest()
        let epoch = ble.activitySessionGeneration
        pendingAlarmRequest = PendingAlarmRequest(
            expectedSubtype: expectedSubtype,
            expectedAlarmID: expectedAlarmID,
            operation: operation,
            sessionEpoch: epoch
        )
        isAlarmMutationPending = true
        ble.sendCommand(frame)
        showToast(pendingToast, icon: "alarm.fill")

        alarmAckTimeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard !Task.isCancelled, let self else { return }
            guard let req = self.pendingAlarmRequest, req.sessionEpoch == epoch else { return }
            self.pendingAlarmRequest = nil
            self.alarmAckTimeoutTask = nil
            self.isAlarmMutationPending = false
            if !self.hasConfirmedWatchAlarms {
                self.alarmSyncTimedOutSessionEpoch = epoch
                if !req.isQuery {
                    self.ambiguousAlarmWriteSessionEpoch = epoch
                }
                self.appendLog(.warn, "[闹钟 17,\(req.expectedSubtype)] 等待手表确认超时（4s 无响应）；当前固件未响应 BLE 闹钟同步，请直接在手表端管理闹钟")
                self.showToast("手表未响应闹钟同步，请直接在手表端设置闹钟", icon: "exclamationmark.triangle.fill")
            } else if !req.isQuery {
                // 本会话已有未确认写入超时：锁定当前 BLE 会话的后续全部闹钟写入（即使后续收到 (17,0) 亦不解锁，彻底杜绝迟到 ACK 错配新写入），同时拉取一次只读 (17,0) 对齐展示
                self.ambiguousAlarmWriteSessionEpoch = epoch
                self.appendLog(.warn, "[闹钟 17,\(req.expectedSubtype)] 写入确认超时（4s），已锁定本会话后续闹钟修改并发起 (17,0) 只读列表刷新")
                self.ble.sendCommand(XiaomiWearProtocol.buildAlarmsQuery())
                self.showToast("上次闹钟写入超时，为防延迟应答串扰，请重新连接手表后再修改闹钟", icon: "exclamationmark.triangle.fill")
            } else {
                self.appendLog(.warn, "[闹钟 17,0] 闹钟列表核对超时（4s），请稍后点刷新重试")
                self.showToast("手表闹钟列表核对超时，请稍后点刷新重试", icon: "exclamationmark.triangle.fill")
            }
        }
    }

    /// 写入前门禁：若当前 BLE 会话曾出现未确认写入超时，锁定本会话后续全部闹钟写入直至重建新 BLE 会话，防止延迟 ACK 错配新请求
    private func guardAlarmWritableInCurrentSession() -> Bool {
        guard ambiguousAlarmWriteSessionEpoch != ble.activitySessionGeneration else {
            appendLog(.warn, "[闹钟同步] 本会话存在超时未确认的闹钟写入，已锁定修改直至重新连接手表；发起 (17,0) 只读刷新")
            ble.sendCommand(XiaomiWearProtocol.buildAlarmsQuery())
            showToast("上次闹钟写入超时，为防延迟应答串扰，请重新连接手表后再修改闹钟", icon: "exclamationmark.triangle.fill")
            return false
        }
        return true
    }

    func refreshAlarmsFromWatch() {
        haptic(.light)
        guard ble.connectionPhase.isEncryptedReady else {
            showToast("请先连接 Redmi Watch 2 再刷新闹钟", icon: "applewatch.radiowaves.left.and.right")
            return
        }
        guard !isAlarmBLESyncUnsupportedOnFirmware else {
            appendLog(.info, "[固件限制] 当前固件（如 K65 v1.2.253）不支持 BLE 闹钟同步，请在手表端直接管理闹钟")
            showToast("当前固件不支持手机同步闹钟，请在手表端直接设置", icon: "exclamationmark.circle")
            return
        }
        guard !isAlarmMutationPending else {
            showToast("正在等待手表确认闹钟请求…", icon: "alarm.fill")
            return
        }
        beginPendingAlarmRequest(
            expectedSubtype: 0,
            expectedAlarmID: nil,
            operation: .query,
            frame: XiaomiWearProtocol.buildAlarmsQuery(),
            pendingToast: "已发送闹钟查询，等待手表确认…"
        )
    }

    func toggleAlarm(_ alarm: WatchAlarm) {
        guard let current = alarms.first(where: { $0.id == alarm.id }) else { return }
        guard ble.connectionPhase.isEncryptedReady else {
            showToast("请先连接 Redmi Watch 2 再启停闹钟", icon: "applewatch.radiowaves.left.and.right")
            return
        }
        guard !isAlarmBLESyncUnsupportedOnFirmware else {
            appendLog(.info, "[固件限制] 当前固件不支持 BLE 启停闹钟，已拦截未确认修改")
            showToast("当前固件不支持手机同步闹钟，请在手表端直接操作", icon: "exclamationmark.circle")
            return
        }
        guard !isAlarmMutationPending else {
            showToast("上一条闹钟操作正在等待手表确认…", icon: "alarm.fill")
            return
        }
        guard guardAlarmWritableInCurrentSession() else { return }
        haptic(.light)
        var updated = current
        updated.isEnabled.toggle()
        let isExisting = updated.firmwareIndex > 0
        let frame = isExisting
            ? XiaomiWearProtocol.buildAlarmSetEnabled(updated)
            : XiaomiWearProtocol.buildAlarmCreate(updated)
        beginPendingAlarmRequest(
            expectedSubtype: isExisting ? 5 : 1,
            expectedAlarmID: isExisting ? updated.firmwareIndex : nil,
            operation: .toggle(updated),
            frame: frame,
            pendingToast: "已发送\(updated.isEnabled ? "开启" : "关闭")闹钟 \(updated.formattedTime)，等待手表确认…"
        )
    }

    func updateAlarm(_ alarm: WatchAlarm) {
        guard alarms.contains(where: { $0.id == alarm.id }) else { return }
        guard ble.connectionPhase.isEncryptedReady else {
            showToast("请先连接 Redmi Watch 2 再修改闹钟", icon: "applewatch.radiowaves.left.and.right")
            return
        }
        guard !isAlarmBLESyncUnsupportedOnFirmware else {
            appendLog(.info, "[固件限制] 当前固件不支持 BLE 修改闹钟，已拦截未确认修改")
            showToast("当前固件不支持手机同步闹钟，请在手表端直接修改", icon: "exclamationmark.circle")
            return
        }
        guard !isAlarmMutationPending else {
            showToast("上一条闹钟操作正在等待手表确认…", icon: "alarm.fill")
            return
        }
        guard guardAlarmWritableInCurrentSession() else { return }
        haptic(.medium)
        let isExisting = alarm.firmwareIndex > 0
        let frame = isExisting
            ? XiaomiWearProtocol.buildAlarmUpdate(alarm)
            : XiaomiWearProtocol.buildAlarmCreate(alarm)
        beginPendingAlarmRequest(
            expectedSubtype: isExisting ? 2 : 1,
            expectedAlarmID: isExisting ? alarm.firmwareIndex : nil,
            operation: .update(alarm),
            frame: frame,
            pendingToast: "已发送修改闹钟 \(alarm.formattedTime)，等待手表确认…"
        )
    }

    func addAlarm(hour: Int, minute: Int, label: String, repeatMask: UInt8 = 0x7F) {
        guard ble.connectionPhase.isEncryptedReady else {
            showToast("请先连接 Redmi Watch 2 再添加闹钟", icon: "applewatch.radiowaves.left.and.right")
            return
        }
        guard !isAlarmBLESyncUnsupportedOnFirmware else {
            appendLog(.info, "[固件限制] 当前固件不支持 BLE 新建闹钟，已拦截未确认写入")
            showToast("当前固件不支持手机写入闹钟，请在手表端直接添加", icon: "exclamationmark.circle")
            return
        }
        guard !isAlarmMutationPending else {
            showToast("上一条闹钟操作正在等待手表确认…", icon: "alarm.fill")
            return
        }
        guard guardAlarmWritableInCurrentSession() else { return }
        haptic(.medium)
        let item = WatchAlarm(
            firmwareIndex: 0,
            hour: hour,
            minute: minute,
            label: label.trimmingCharacters(in: .whitespacesAndNewlines),
            isEnabled: true,
            repeatMask: repeatMask
        )
        // 新建闹钟发 Clock.ADD_CLOCK (17,1)，绝不伪造猜测 ID；仅在 ACK 返回真实 ID 或 (17,0) 列表返回后才入列！
        beginPendingAlarmRequest(
            expectedSubtype: 1,
            expectedAlarmID: nil,
            operation: .add(item),
            frame: XiaomiWearProtocol.buildAlarmCreate(item),
            pendingToast: "已发送新建闹钟 \(item.formattedTime)，等待手表确认…"
        )
    }

    func deleteAlarm(_ alarm: WatchAlarm) {
        guard alarms.contains(where: { $0.id == alarm.id }) else { return }
        guard ble.connectionPhase.isEncryptedReady else {
            showToast("请先连接 Redmi Watch 2 再删除闹钟", icon: "applewatch.radiowaves.left.and.right")
            return
        }
        guard !isAlarmBLESyncUnsupportedOnFirmware else {
            appendLog(.info, "[固件限制] 当前固件不支持 BLE 删除闹钟，已拦截未确认删除")
            showToast("当前固件不支持手机删除闹钟，请在手表端直接操作", icon: "exclamationmark.circle")
            return
        }
        guard !isAlarmMutationPending else {
            showToast("上一条闹钟操作正在等待手表确认…", icon: "alarm.fill")
            return
        }
        guard guardAlarmWritableInCurrentSession() else { return }
        haptic(.light)
        beginPendingAlarmRequest(
            expectedSubtype: 4,
            expectedAlarmID: alarm.firmwareIndex > 0 ? alarm.firmwareIndex : nil,
            operation: .delete(alarm),
            frame: XiaomiWearProtocol.buildAlarmDelete(alarm),
            pendingToast: "已发送删除闹钟 \(alarm.formattedTime)，等待手表确认…"
        )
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

    // MARK: - HealthKit (One-Way Upload: Watch -> GlacierWatch -> Apple Health)

    func syncFullHealthToHealthKit() {
        guard !isSyncingHealthKit else { return }
        commitHealthBundleNow()
    }

    private func setPendingHealthKitUpload(_ pending: Bool) {
        hasPendingHealthKitUpload = pending
        UserDefaults.standard.set(pending, forKey: DefaultsKey.pendingHKUpload)
    }

    nonisolated private static var pendingHealthKitQueueFileURL: URL {
        let fm = FileManager.default
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fm.temporaryDirectory
        let dir = base.appendingPathComponent("GlacierWatch", isDirectory: true)
        if !fm.fileExists(atPath: dir.path) {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir.appendingPathComponent("pending_hk_uploads_v1.json")
    }

    private func allocateMonotonicHealthKitSyncVersion(at now: Date = Date()) -> Int {
        let base = max(1, Int(now.timeIntervalSince1970))
        let next = max(base, lastAssignedHealthKitSyncVersion + 1)
        lastAssignedHealthKitSyncVersion = next
        return next
    }

    private static func sleepNightDedupKey(_ night: SleepNightSummary) -> String {
        night.stableSessionKey.isEmpty ? night.id.uuidString : night.stableSessionKey
    }

    /// 过滤掉已被更高 `syncVersion` 上传或已在队列中存在更新版本的睡眠记录，彻底防止旧日重试回退 HealthKit 中较新的睡眠分期！
    private func nonSupersededWatchNights(for payload: PendingHealthKitUploadPayload) -> [SleepNightSummary] {
        var newerQueuedKeys = Set<String>()
        for other in pendingHealthKitUploadQueue where other.dayKey != payload.dayKey || other.generation != payload.generation {
            if other.syncVersion > payload.syncVersion || other.generation > payload.generation {
                for n in other.watchNights {
                    newerQueuedKeys.insert(Self.sleepNightDedupKey(n))
                }
            }
        }
        return payload.watchNights.filter { night in
            let key = Self.sleepNightDedupKey(night)
            if let uploadedVer = lastUploadedSleepSyncVersionByKey[key], uploadedVer >= payload.syncVersion {
                return false
            }
            if newerQueuedKeys.contains(key) {
                return false
            }
            return true
        }
    }

    private func recordUploadedSleepSyncVersions(nights: [SleepNightSummary], syncVersion: Int) {
        guard !nights.isEmpty else { return }
        var changed = false
        for night in nights {
            let key = Self.sleepNightDedupKey(night)
            let prev = lastUploadedSleepSyncVersionByKey[key] ?? 0
            if syncVersion > prev {
                lastUploadedSleepSyncVersionByKey[key] = syncVersion
                changed = true
            }
        }
        guard changed else { return }
        if lastUploadedSleepSyncVersionByKey.count > 200 {
            let topEntries = lastUploadedSleepSyncVersionByKey.sorted { $0.value > $1.value }.prefix(200)
            lastUploadedSleepSyncVersionByKey = Dictionary(uniqueKeysWithValues: topEntries.map { ($0.key, $0.value) })
        }
        if let encoded = try? JSONEncoder().encode(lastUploadedSleepSyncVersionByKey) {
            UserDefaults.standard.set(encoded, forKey: DefaultsKey.uploadedSleepSyncVersions)
        }
    }

    private func makeCurrentHealthKitUploadPayload(generation: UInt64) -> PendingHealthKitUploadPayload {
        let now = Date()
        let syncVer = allocateMonotonicHealthKitSyncVersion(at: now)
        let watchNights = sleepNights.filter { $0.source == .watchOriginal || $0.source == .watchRefined }
        return PendingHealthKitUploadPayload(
            dayKey: dailySnapshot.dayKey,
            snapshot: dailySnapshot,
            watchNights: watchNights,
            isLiveWatchData: hasRealWatchHealthData,
            queuedAt: now,
            generation: generation,
            syncVersion: syncVer
        )
    }

    #if !FREE_SIGN_NO_HEALTHKIT
    private static func sanitizeAndMergePendingHealthKitPayloads(
        _ items: [PendingHealthKitUploadPayload]
    ) -> [PendingHealthKitUploadPayload] {
        var byDay: [String: PendingHealthKitUploadPayload] = [:]
        for item in items {
            guard !item.dayKey.isEmpty else { continue }
            let watchOnly = item.watchNights.filter { $0.source == .watchOriginal || $0.source == .watchRefined }
            let clean = PendingHealthKitUploadPayload(
                dayKey: item.dayKey,
                snapshot: item.snapshot,
                watchNights: watchOnly,
                isLiveWatchData: item.isLiveWatchData,
                queuedAt: item.queuedAt,
                generation: item.generation,
                syncVersion: item.syncVersion
            )
            if let existing = byDay[clean.dayKey] {
                if clean.generation >= existing.generation {
                    byDay[clean.dayKey] = clean
                }
            } else {
                byDay[clean.dayKey] = clean
            }
        }
        return byDay.values.sorted { $0.dayKey < $1.dayKey }
    }

    /// 若启动于设备首次解锁前 (BFU) 导致磁盘队列暂不可读，解锁后重新加载并与内存暂存载荷合并（绝不覆写丢失磁盘历史！）
    private func reloadDeferredPendingHealthKitQueueIfNeeded() {
        guard pendingHealthKitQueueLoadDeferred else { return }
        let url = Self.pendingHealthKitQueueFileURL
        guard FileManager.default.fileExists(atPath: url.path) else {
            pendingHealthKitQueueLoadDeferred = false
            persistPendingHealthKitUploadQueue()
            return
        }
        do {
            let data = try Data(contentsOf: url)
            let decoded = try JSONDecoder().decode([PendingHealthKitUploadPayload].self, from: data)
            let diskPayloads = Self.sanitizeAndMergePendingHealthKitPayloads(decoded)
            let diskMaxGen = diskPayloads.map(\.generation).max() ?? 0
            let diskMaxSyncVer = diskPayloads.map(\.syncVersion).max() ?? 0
            var nextSyncVer = max(lastAssignedHealthKitSyncVersion, diskMaxSyncVer)
            // 将 BFU 期间内存暂存的载荷代际与 syncVersion 平移至磁盘最大值之上，确保新采集数据永远高于磁盘旧版本
            let rebasedInMemory: [PendingHealthKitUploadPayload] = pendingHealthKitUploadQueue.map { item in
                var copy = item
                copy.generation = diskMaxGen &+ max(1, item.generation)
                if copy.syncVersion <= nextSyncVer {
                    nextSyncVer += 1
                    copy.syncVersion = nextSyncVer
                } else {
                    nextSyncVer = copy.syncVersion
                }
                return copy
            }
            let merged = Self.sanitizeAndMergePendingHealthKitPayloads(diskPayloads + rebasedInMemory)
            pendingHealthKitUploadQueue = merged
            healthKitUploadRequestedGeneration = max(
                healthKitUploadRequestedGeneration,
                merged.map(\.generation).max() ?? diskMaxGen
            )
            lastAssignedHealthKitSyncVersion = max(
                lastAssignedHealthKitSyncVersion,
                merged.map(\.syncVersion).max() ?? nextSyncVer
            )
            pendingHealthKitQueueLoadDeferred = false
            persistPendingHealthKitUploadQueue()
            appendLog(.info, "[HealthKit待上传队列] 已恢复读取并合并磁盘待传队列（共 \(merged.count) 天）")
        } catch is DecodingError {
            pendingHealthKitQueueLoadDeferred = false
            persistPendingHealthKitUploadQueue()
        } catch {
            // 仍处于 BFU 不可读状态：保持 deferred 为 true，严禁覆写或清空磁盘原文件
            setPendingHealthKitUpload(true)
        }
    }
    #endif

    private func persistPendingHealthKitUploadQueue() {
        #if FREE_SIGN_NO_HEALTHKIT
        pendingHealthKitUploadQueue.removeAll()
        setPendingHealthKitUpload(false)
        try? FileManager.default.removeItem(at: Self.pendingHealthKitQueueFileURL)
        #else
        if pendingHealthKitQueueLoadDeferred {
            reloadDeferredPendingHealthKitQueueIfNeeded()
            if pendingHealthKitQueueLoadDeferred {
                setPendingHealthKitUpload(true)
            }
            return
        }
        let url = Self.pendingHealthKitQueueFileURL
        if pendingHealthKitUploadQueue.isEmpty {
            try? FileManager.default.removeItem(at: url)
            setPendingHealthKitUpload(false)
            return
        }
        setPendingHealthKitUpload(true)
        do {
            let data = try JSONEncoder().encode(pendingHealthKitUploadQueue)
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {
            appendLog(.warn, "[HealthKit待上传队列] 落盘失败：\(error.localizedDescription)")
        }
        #endif
    }

    private func loadPersistedPendingHealthKitUploadQueue() {
        #if FREE_SIGN_NO_HEALTHKIT
        pendingHealthKitUploadQueue.removeAll()
        lastUploadedSleepSyncVersionByKey.removeAll()
        setPendingHealthKitUpload(false)
        try? FileManager.default.removeItem(at: Self.pendingHealthKitQueueFileURL)
        #else
        if let verData = UserDefaults.standard.data(forKey: DefaultsKey.uploadedSleepSyncVersions),
           let decodedVers = try? JSONDecoder().decode([String: Int].self, from: verData) {
            lastUploadedSleepSyncVersionByKey = decodedVers
            lastAssignedHealthKitSyncVersion = max(
                lastAssignedHealthKitSyncVersion,
                decodedVers.values.max() ?? 0
            )
        }
        let url = Self.pendingHealthKitQueueFileURL
        guard FileManager.default.fileExists(atPath: url.path) else {
            pendingHealthKitQueueLoadDeferred = false
            pendingHealthKitUploadQueue = []
            // 兼容旧版 Bool 标记迁移：若有旧标记且当前已载入手表数据，立即转为不可变按日载荷落盘
            let legacyFlag = UserDefaults.standard.bool(forKey: DefaultsKey.pendingHKUpload)
            if legacyFlag && hasRealWatchHealthData {
                healthKitUploadRequestedGeneration &+= 1
                let migrated = makeCurrentHealthKitUploadPayload(generation: healthKitUploadRequestedGeneration)
                enqueuePendingHealthKitPayload(migrated)
            } else {
                setPendingHealthKitUpload(false)
            }
            return
        }
        do {
            let data = try Data(contentsOf: url)
            let decoded = try JSONDecoder().decode([PendingHealthKitUploadPayload].self, from: data)
            pendingHealthKitQueueLoadDeferred = false
            pendingHealthKitUploadQueue = Self.sanitizeAndMergePendingHealthKitPayloads(decoded)
            healthKitUploadRequestedGeneration = max(
                healthKitUploadRequestedGeneration,
                pendingHealthKitUploadQueue.map(\.generation).max() ?? 0
            )
            lastAssignedHealthKitSyncVersion = max(
                lastAssignedHealthKitSyncVersion,
                pendingHealthKitUploadQueue.map(\.syncVersion).max() ?? 0
            )
            setPendingHealthKitUpload(!pendingHealthKitUploadQueue.isEmpty)
        } catch let decodingError as DecodingError {
            pendingHealthKitQueueLoadDeferred = false
            pendingHealthKitUploadQueue = []
            setPendingHealthKitUpload(false)
            appendLog(.warn, "[HealthKit待上传队列] 历史队列文件解码失败：\(decodingError.localizedDescription)")
        } catch {
            // 文件存在但无法读取（如 BFU 首次解锁前受保护）：严禁清空或覆写磁盘，标记 deferred 待解锁后合并重载
            pendingHealthKitQueueLoadDeferred = true
            setPendingHealthKitUpload(true)
            appendLog(.info, "[HealthKit待上传队列] 设备尚未完成首次解锁，暂缓读取磁盘待传队列并保留原文件（\(error.localizedDescription)）")
        }
        #endif
    }

    private func enqueuePendingHealthKitPayload(_ payload: PendingHealthKitUploadPayload) {
        #if !FREE_SIGN_NO_HEALTHKIT
        if let idx = pendingHealthKitUploadQueue.firstIndex(where: { $0.dayKey == payload.dayKey }) {
            if payload.generation >= pendingHealthKitUploadQueue[idx].generation {
                pendingHealthKitUploadQueue[idx] = payload
            }
        } else {
            pendingHealthKitUploadQueue.append(payload)
        }
        pendingHealthKitUploadQueue.sort { $0.dayKey < $1.dayKey }
        persistPendingHealthKitUploadQueue()
        #endif
    }

    private func removePendingHealthKitPayload(dayKey: String, completedGeneration: UInt64) {
        #if !FREE_SIGN_NO_HEALTHKIT
        let before = pendingHealthKitUploadQueue.count
        pendingHealthKitUploadQueue.removeAll { entry in
            entry.dayKey == dayKey && entry.generation <= completedGeneration
        }
        if pendingHealthKitUploadQueue.count != before || hasPendingHealthKitUpload != !pendingHealthKitUploadQueue.isEmpty {
            persistPendingHealthKitUploadQueue()
        }
        #endif
    }

    /// 锁屏解锁或回到前台后，自动补传后台同步期间暂存的不可变按日手表健康快照至 Apple 健康（跨午夜/重启不丢昨日指标）
    private func flushPendingHealthKitUploadIfNeeded() async {
        #if FREE_SIGN_NO_HEALTHKIT
        if !pendingHealthKitUploadQueue.isEmpty || hasPendingHealthKitUpload {
            pendingHealthKitUploadQueue.removeAll()
            persistPendingHealthKitUploadQueue()
        }
        return
        #else
        reloadDeferredPendingHealthKitQueueIfNeeded()
        if pendingHealthKitQueueLoadDeferred {
            return
        }
        guard !pendingHealthKitUploadQueue.isEmpty else {
            if hasPendingHealthKitUpload {
                persistPendingHealthKitUploadQueue()
            }
            return
        }
        healthKit.refreshWriteAuthorizationStatus()
        guard UIApplication.shared.isProtectedDataAvailable else { return }
        // 若暂时未获写权限，仅跳过排空而不删除已落盘的历史快照，待用户重新授权后仍可完整补传
        guard healthKit.isAuthorized else { return }
        if isSyncingHealthKit {
            // 若此刻在途 HealthKit 写入正因先前锁屏而即将返回失败，记录解锁补传信号以待在途释放后立刻重排空
            pendingUnlockDrainRequested = true
            return
        }
        await drainAutoHealthKitUploadsIfPossible()
        #endif
    }

    /// 手表同步完成后，若已获 Apple 健康写权限，先将不可变按日快照入队落盘，再按序单向上传至 Apple 健康；锁屏或重启跨午夜绝不丢失昨日数据！
    private func autoUploadWatchDataToAppleHealthIfAuthorized() async {
        #if !FREE_SIGN_NO_HEALTHKIT
        reloadDeferredPendingHealthKitQueueIfNeeded()
        healthKit.refreshWriteAuthorizationStatus()
        guard healthKit.isAuthorized, hasRealWatchHealthData else { return }
        // 先单调递增代际并将当日不可变快照持久化入队，再尝试排空上传，彻底杜绝锁屏/跨午夜/并发完成丢数据！
        healthKitUploadRequestedGeneration &+= 1
        let payload = makeCurrentHealthKitUploadPayload(generation: healthKitUploadRequestedGeneration)
        enqueuePendingHealthKitPayload(payload)
        await drainAutoHealthKitUploadsIfPossible()
        #endif
    }

    #if !FREE_SIGN_NO_HEALTHKIT
    private func drainAutoHealthKitUploadsIfPossible() async {
        reloadDeferredPendingHealthKitQueueIfNeeded()
        if pendingHealthKitQueueLoadDeferred {
            return
        }
        guard !pendingHealthKitUploadQueue.isEmpty else {
            if hasPendingHealthKitUpload {
                persistPendingHealthKitUploadQueue()
            }
            return
        }
        guard UIApplication.shared.isProtectedDataAvailable else {
            appendLog(.info, "[HealthKit待上传] 手机锁屏中，已持久暂存 \(pendingHealthKitUploadQueue.count) 份按日手表快照，解锁后自动单向补传 Apple 健康")
            return
        }
        guard !isSyncingHealthKit else { return }
        isSyncingHealthKit = true
        var retryAfterRelease = false
        var failedDayKeysThisPass = Set<String>()

        while let nextPayload = pendingHealthKitUploadQueue.first(where: { !failedDayKeysThisPass.contains($0.dayKey) }) {
            pendingUnlockDrainRequested = false
            guard healthKit.isAuthorized else {
                // 未授权时保留队列不删除，待用户重新授权后补传
                break
            }
            guard UIApplication.shared.isProtectedDataAvailable else {
                appendLog(.info, "[HealthKit待上传] 补传期间设备锁屏，已保留 \(pendingHealthKitUploadQueue.count) 份按日快照待解锁自动补传")
                break
            }
            let nightsToUpload = nonSupersededWatchNights(for: nextPayload)
            let primaryNight = nightsToUpload.first(where: { !$0.isNap }) ?? nightsToUpload.first
            do {
                let summary = try await healthKit.saveFullDailyBundle(
                    night: primaryNight,
                    extraNights: nightsToUpload,
                    snapshot: nextPayload.snapshot,
                    isLiveWatchData: nextPayload.isLiveWatchData,
                    syncVersion: nextPayload.syncVersion
                )
                recordUploadedSleepSyncVersions(nights: nightsToUpload, syncVersion: nextPayload.syncVersion)
                healthKitUploadCompletedGeneration = max(healthKitUploadCompletedGeneration, nextPayload.generation)
                removePendingHealthKitPayload(dayKey: nextPayload.dayKey, completedGeneration: nextPayload.generation)
                appendLog(.rx, "[HealthKit单向上传 \(nextPayload.dayKey)] \(summary)")
            } catch {
                if HealthKitManager.isDatabaseInaccessibleError(error) {
                    if pendingUnlockDrainRequested && UIApplication.shared.isProtectedDataAvailable {
                        retryAfterRelease = true
                        appendLog(.info, "[HealthKit待上传] 写入返回期间检测到设备已解锁，释放后立即重试补传")
                    } else {
                        appendLog(.info, "[HealthKit待上传] 健康数据库锁屏加密暂不可写，已保留 \(pendingHealthKitUploadQueue.count) 份按日快照待解锁自动补传")
                    }
                    break
                } else {
                    // 非锁屏错误（临时失败/取消等）：绝不静默删除待传快照，本轮标记跳过以继续排空其余日期（零队头阻塞 + 零数据丢失）！
                    failedDayKeysThisPass.insert(nextPayload.dayKey)
                    healthKit.refreshWriteAuthorizationStatus()
                    appendLog(.warn, "[HealthKit待上传延后重试 \(nextPayload.dayKey)] 写入未完成（已保留快照待重试，继续排空其余日期）：\(error.localizedDescription)")
                    if !healthKit.isAuthorized {
                        break
                    }
                    continue
                }
            }
        }

        if pendingUnlockDrainRequested && !pendingHealthKitUploadQueue.isEmpty && UIApplication.shared.isProtectedDataAvailable && healthKit.isAuthorized {
            retryAfterRelease = true
        }
        pendingUnlockDrainRequested = false
        isSyncingHealthKit = false
        if retryAfterRelease {
            await drainAutoHealthKitUploadsIfPossible()
        }
    }
    #endif

    func testHealthKitAuthorizationOnly() {
        guard !isSyncingHealthKit else { return }
        haptic(.light)
        isSyncingHealthKit = true
        Task {
            let ok = await healthKit.requestAuthorization()
            self.isSyncingHealthKit = false
            if ok {
                appendLog(.rx, "Apple 健康单向写入权限已通过")
                showToast("Apple 健康已授权，将单向上传手表数据", icon: "heart.fill")
                await flushPendingHealthKitUploadIfNeeded()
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
        #if !FREE_SIGN_NO_HEALTHKIT
        reloadDeferredPendingHealthKitQueueIfNeeded()
        #endif
        healthKitUploadRequestedGeneration &+= 1
        let targetGen = healthKitUploadRequestedGeneration
        let payload = makeCurrentHealthKitUploadPayload(generation: targetGen)
        #if !FREE_SIGN_NO_HEALTHKIT
        // 已授权时先以原始 targetGen 入队持久化，确保写入期间设备解锁可感知队列并触发重试；未授权时不预入队
        let preEnqueued = healthKit.isAuthorized
        if preEnqueued {
            enqueuePendingHealthKitPayload(payload)
        }
        pendingUnlockDrainRequested = false
        #endif
        let nightsToUpload = nonSupersededWatchNights(for: payload)
        let primaryNight: SleepNightSummary? = {
            if let active = activeSleepNight,
               nightsToUpload.contains(where: { Self.sleepNightDedupKey($0) == Self.sleepNightDedupKey(active) }) {
                return active
            }
            return nightsToUpload.first(where: { !$0.isNap }) ?? nightsToUpload.first
        }()
        Task {
            #if !FREE_SIGN_NO_HEALTHKIT
            var shouldDrainFollowUp = false
            #endif
            do {
                let summary = try await healthKit.saveFullDailyBundle(
                    night: primaryNight,
                    extraNights: nightsToUpload,
                    snapshot: payload.snapshot,
                    isLiveWatchData: payload.isLiveWatchData,
                    syncVersion: payload.syncVersion
                )
                recordUploadedSleepSyncVersions(nights: nightsToUpload, syncVersion: payload.syncVersion)
                healthKitUploadCompletedGeneration = max(healthKitUploadCompletedGeneration, targetGen)
                removePendingHealthKitPayload(dayKey: payload.dayKey, completedGeneration: targetGen)
                #if !FREE_SIGN_NO_HEALTHKIT
                if !pendingHealthKitUploadQueue.isEmpty && UIApplication.shared.isProtectedDataAvailable && healthKit.isAuthorized {
                    shouldDrainFollowUp = true
                }
                #endif
                appendLog(.rx, "HealthKit 单向上传成功: \(summary)")
                showToast(summary, icon: "heart.fill")
            } catch {
                #if FREE_SIGN_NO_HEALTHKIT
                exportHealthPayloadToClipboard()
                appendLog(.info, "免费自签兜底：已复制睡眠四分期与体能 JSON 到剪贴板")
                showToast("已复制健康 JSON 到剪贴板", icon: "doc.on.clipboard.fill")
                #else
                if HealthKitManager.isDatabaseInaccessibleError(error) {
                    // 始终复用发起前分配的原始 targetGen 入队（绝不覆写等待期间新同步的更高代际同日快照）
                    enqueuePendingHealthKitPayload(payload)
                    if (pendingUnlockDrainRequested || UIApplication.shared.isProtectedDataAvailable) && healthKit.isAuthorized {
                        shouldDrainFollowUp = true
                    }
                    appendLog(.info, "[HealthKit待上传] 健康数据库锁屏加密暂不可写，已落盘暂存待解锁自动补传")
                    showToast("设备锁屏暂不可写，解锁后将自动补传 Apple 健康", icon: "lock.fill")
                } else {
                    healthKit.refreshWriteAuthorizationStatus()
                    // 仅当用户明确未授权且本次手动提交曾预入队时移除该次 targetGen；若仍已授权则保留快照绝不丢弃数据
                    if !healthKit.isAuthorized && preEnqueued {
                        removePendingHealthKitPayload(dayKey: payload.dayKey, completedGeneration: targetGen)
                    } else if pendingUnlockDrainRequested && !pendingHealthKitUploadQueue.isEmpty && UIApplication.shared.isProtectedDataAvailable && healthKit.isAuthorized {
                        shouldDrainFollowUp = true
                    }
                    appendLog(.warn, "HealthKit 写入失败: \(error.localizedDescription)")
                    showToast("写入失败：请在系统健康中授予权限", icon: "exclamationmark.triangle.fill")
                }
                #endif
            }
            #if !FREE_SIGN_NO_HEALTHKIT
            if pendingUnlockDrainRequested && !pendingHealthKitUploadQueue.isEmpty && UIApplication.shared.isProtectedDataAvailable && healthKit.isAuthorized {
                shouldDrainFollowUp = true
            }
            pendingUnlockDrainRequested = false
            #endif
            self.isSyncingHealthKit = false
            #if !FREE_SIGN_NO_HEALTHKIT
            if shouldDrainFollowUp {
                await self.drainAutoHealthKitUploadsIfPossible()
            }
            #endif
        }
    }

    func exportHealthPayloadToClipboard() {
        let night = activeSleepNight
        let payload: [String: Any] = [
            "hasSleepData": night != nil,
            "sleepScore": night?.score ?? 0,
            "totalSleepMinutes": night?.totalAsleepMinutes ?? 0,
            "deepMinutes": night?.minutes(for: .deep) ?? 0,
            "coreMinutes": night?.minutes(for: .core) ?? 0,
            "remMinutes": night?.minutes(for: .rem) ?? 0,
            "awakeMinutes": night?.minutes(for: .awake) ?? 0,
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
        guard ble.isActivityChannelReady else {
            if !silentIfDisconnected {
                showToast("手表 0053 原始健康通道尚未就绪，请稍候 1–2 秒重试", icon: "exclamationmark.triangle.fill")
            }
            return
        }
        guard !activityTransfer.phase.isRunning else {
            if !silentIfDisconnected {
                showToast("原始健康文件正在拉取中…", icon: "arrow.down.circle")
            }
            return
        }
        sleepSyncStatus = .syncing(detail: "正在通过 0053 通道拉取原始健康与睡眠文件…")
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

    /// 触发后台精算（非阻塞便捷入口，内部复用可等待的单调代际管线）
    func reprocessRawHealthArchive(announceToast: Bool = false) {
        Task { @MainActor in
            await reprocessRawHealthArchiveAsync(announceToast: announceToast, transferReport: nil)
        }
    }

    /// 可等待的后台原始健康档案校验与精算管线（单调 `reprocessGeneration` 杜绝旧任务回写覆写新数据）
    func reprocessRawHealthArchiveAsync(
        announceToast: Bool = false,
        transferReport: XiaomiActivityTransferCoordinator.SyncReport? = nil,
        transferWasAborted: Bool = false
    ) async {
        if let tr = transferReport {
            let breakdown = XiaomiActivityTransferCoordinator.summarizeDiscoveredFileIDs(tr.discoveredFileIDs)
            lastTransferDiscoveredSummary = "0053 清单共 \(tr.discoveredCount) 份：\(breakdown)"
        }
        guard !rawArchive.entries.isEmpty else {
            if transferWasAborted {
                sleepSyncStatus = .failed(reason: "手表 0053 同步被中断或断开")
            } else if let tr = transferReport {
                if tr.isPartialFailure {
                    sleepSyncStatus = .failed(reason: "手表 0053 文件同步异常（列表失败 \(tr.listFailures) / 未取得 \(tr.skippedOrFailedFiles.count) / 落盘失败 \(tr.storageFailures)）")
                } else {
                    let breakdown = XiaomiActivityTransferCoordinator.summarizeDiscoveredFileIDs(tr.discoveredFileIDs)
                    sleepSyncStatus = .noSleepFilesOnWatch(
                        hint: "本次从手表发现 \(tr.discoveredCount) 份文件（\(breakdown)），暂无睡眠记录。若刚使用小米运动健康同步过，手表可能已清空已上传缓存。"
                    )
                }
            }
            if announceToast {
                showToast("当前尚无已归档的原始健康文件", icon: "tray")
            }
            return
        }

        reprocessGeneration &+= 1
        let expectedGen = reprocessGeneration
        let descriptors = rawArchive.makeProcessingDescriptors()
        let mappingSnapshot = stageMapping

        archiveReprocessTask?.cancel()
        let worker = Task.detached(priority: .userInitiated) { () -> (HealthSignalRefinementEngine.ArchiveProcessingOutput, [String: RawHealthArchive.ParseDiagnostic])? in
            let now = Date()
            let batch = RawHealthArchive.loadVerifiedProcessingItems(from: descriptors, now: now)
            guard !Task.isCancelled else { return nil }
            let output = HealthSignalRefinementEngine.processArchiveSnapshot(
                batch.items,
                stageMapping: mappingSnapshot,
                now: now
            )
            guard !Task.isCancelled else { return nil }
            var mergedDiagnostics = batch.integrityFailureDiagnostics
            for (k, v) in output.diagnosticUpdates {
                mergedDiagnostics[k] = v
            }
            return (output, mergedDiagnostics)
        }
        archiveReprocessTask = worker

        guard let (output, mergedDiagnostics) = await worker.value else { return }
        guard expectedGen == self.reprocessGeneration else { return }

        rawArchive.batchUpdateParseDiagnostics(mergedDiagnostics)
        applyRefinedArchiveOutput(
            output,
            transferReport: transferReport,
            transferWasAborted: transferWasAborted,
            announceToast: announceToast
        )
    }

    private static func mergeTimedHeartRateHistory(
        existing: [TimedHeartRatePoint],
        incoming: [TimedHeartRatePoint],
        maxCount: Int = 16
    ) -> [TimedHeartRatePoint] {
        var bySecond: [Int: TimedHeartRatePoint] = [:]
        for p in existing {
            bySecond[Int(p.timestamp.timeIntervalSince1970)] = p
        }
        for p in incoming {
            bySecond[Int(p.timestamp.timeIntervalSince1970)] = p
        }
        let sorted = bySecond.values.sorted { $0.timestamp < $1.timestamp }
        return Array(sorted.suffix(maxCount))
    }

    private func applyRefinedArchiveOutput(
        _ output: HealthSignalRefinementEngine.ArchiveProcessingOutput,
        transferReport: XiaomiActivityTransferCoordinator.SyncReport? = nil,
        transferWasAborted: Bool = false,
        announceToast: Bool
    ) {
        let now = Date()
        let todayKey = DailyHealthSnapshot.makeDayKey(now)
        let report = output.report
        let watchNights = output.sleepNights
        let patch = output.dailyPatch
        refinedWatchReport = report

        var snap = dailySnapshot
        _ = snap.rollOverDayIfNeeded(now: now)

        // P0-2 修复：若后台计算跨过午夜，丢弃昨日累计日补丁并自动以新自然日重算，绝不把昨日步数/热量写入今日！
        let patchMatchesToday = patch.dayKey.isEmpty || patch.dayKey == todayKey
        var appliedWatchDailyMetric = false

        if patchMatchesToday {
            // 1) 各累计指标按独立时间戳比对防旧档倒灌（P1-10 修复）
            if let steps = patch.todaySteps {
                let patchTS = patch.stepsMeasuredAt ?? .distantPast
                let existingTS = snap.stepsMeasuredAt ?? .distantPast
                if !snap.hasRealSteps || patchTS >= existingTS {
                    snap.todaySteps = steps
                    snap.stepsMeasuredAt = patch.stepsMeasuredAt ?? now
                    snap.hasRealSteps = true
                    appliedWatchDailyMetric = true
                }
            }
            if let distM = patch.distanceMeters {
                let patchTS = patch.distanceMeasuredAt ?? .distantPast
                let existingTS = snap.distanceMeasuredAt ?? .distantPast
                if !snap.hasRealDistance || patchTS >= existingTS {
                    snap.distanceKm = (Double(distM) / 1000.0 * 10.0).rounded() / 10.0
                    snap.distanceMeasuredAt = patch.distanceMeasuredAt ?? now
                    snap.hasRealDistance = true
                    appliedWatchDailyMetric = true
                }
            } else if !snap.hasRealDistance && snap.hasRealSteps {
                snap.distanceKm = (Double(snap.todaySteps) * 0.00072 * 10.0).rounded() / 10.0
            }
            if let kcal = patch.activeCalories {
                let patchTS = patch.caloriesMeasuredAt ?? .distantPast
                let existingTS = snap.caloriesMeasuredAt ?? .distantPast
                if !snap.hasWatchCalories || patchTS >= existingTS {
                    snap.activeCalories = kcal
                    snap.caloriesMeasuredAt = patch.caloriesMeasuredAt ?? now
                    snap.hasWatchCalories = true
                    appliedWatchDailyMetric = true
                }
            }
            if let stand = patch.standHours {
                let patchTS = patch.standHoursMeasuredAt ?? .distantPast
                let existingTS = snap.standHoursMeasuredAt ?? .distantPast
                if !snap.hasWatchStandHours || patchTS >= existingTS {
                    snap.standHours = stand
                    snap.standHoursMeasuredAt = patch.standHoursMeasuredAt ?? now
                    snap.hasWatchStandHours = true
                    appliedWatchDailyMetric = true
                }
            }
            if let restHR = patch.restingHeartRate {
                snap.restingHeartRate = restHR
                snap.hasWatchRestingHR = true
                appliedWatchDailyMetric = true
            }

            // 2) 当前心率与心率历史均按时间戳合并去重，绝不让旧归档分钟心率抹掉最新 BLE 实时心率历史！
            if let curHR = patch.currentHeartRate {
                let patchTS = patch.currentHeartRateMeasuredAt ?? .distantPast
                let existingTS = snap.currentHeartRateMeasuredAt ?? .distantPast
                if !snap.hasRealHeartRate || patchTS >= existingTS {
                    snap.currentHeartRate = curHR
                    snap.currentHeartRateMeasuredAt = patch.currentHeartRateMeasuredAt ?? now
                    snap.hasRealHeartRate = true
                    appliedWatchDailyMetric = true
                }
            }
            if let timedHR = patch.timedHeartRatePoints, !timedHR.isEmpty {
                snap.timedHeartRateHistory = Self.mergeTimedHeartRateHistory(
                    existing: snap.timedHeartRateHistory,
                    incoming: timedHR
                )
                snap.heartRateHistory = snap.timedHeartRateHistory.map(\.bpm)
            }

            // 3) 血氧（P1-15 修复）：按最新测量时间戳更新
            if let spo2 = patch.latestSpO2 {
                let patchTS = patch.latestSpO2MeasuredAt ?? .distantPast
                let existingTS = snap.latestSpO2MeasuredAt ?? .distantPast
                if !snap.hasRealSpO2 || patchTS >= existingTS {
                    snap.latestSpO2 = spo2
                    snap.latestSpO2MeasuredAt = patch.latestSpO2MeasuredAt ?? now
                    snap.hasRealSpO2 = true
                    appliedWatchDailyMetric = true
                    if let minS = patch.minSpO2 { snap.minSpO2 = minS }
                    if let maxS = patch.maxSpO2 { snap.maxSpO2 = maxS }
                    if let spo2Hist = patch.spo2History, !spo2Hist.isEmpty { snap.spo2History = spo2Hist }
                }
            }

            // 4) 压力
            if let avgStress = patch.averageStress {
                snap.stress.averageStress = avgStress
                snap.stress.gradeText = avgStress < 35 ? "轻松" : (avgStress < 55 ? "适中" : "偏高")
                snap.hasRealStress = true
                appliedWatchDailyMetric = true
            }
            if let buckets = patch.stressBuckets, !buckets.isEmpty {
                snap.stress.allDayBuckets = buckets
            }
        } else {
            appendLog(.info, "[精算引擎] 检测到后台计算跨午夜 (patch=\(patch.dayKey) != today=\(todayKey))，已跳过昨日累计补丁并触发新自然日重算")
            reprocessRawHealthArchive(announceToast: false)
        }

        // 5) HRV（实测 Type 1 RR 间期，单合格窗同源 HealthKit 写入资格）
        if patch.hrvIsFromRealRR, let sdnn = patch.hrvSDNNMs {
            snap.stress.hrvSDNNMs = sdnn
            snap.hasRealWatchHRV = true
            snap.isHRVHealthKitEligible = patch.hrvIsHealthKitEligible
            snap.hrvHealthKitSDNNMs = patch.hrvHealthKitSDNNMs
            snap.watchHRVRMSSDMs = patch.hrvRMSSDMs
            snap.hrvMeasurementStart = patch.hrvWindowStart
            snap.hrvMeasurementEnd = patch.hrvWindowEnd
            snap.hrvSourceFileIDHex = patch.hrvSourceFileIDHex
            appliedWatchDailyMetric = true
            if let base = snap.baselineHRVMs, base > 0 {
                snap.stress.hrvBaselineDeltaPercent = Int(((sdnn - base) / base * 100.0).rounded())
            }
        } else {
            if snap.hasRealWatchHRV {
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

        // 5.5) 纯手表 28 天本地趋势基线与 7/28 日负荷（来自 RawHealthArchive 历史手表文件，零 Apple 健康回读）
        if let baseRHR = patch.watchBaselineRestingHR {
            snap.baselineRestingHR = baseRHR
        }
        if let baseHRV = patch.watchBaselineHRVMs {
            snap.baselineHRVMs = baseHRV
            if snap.hasRealWatchHRV && snap.stress.hrvSDNNMs > 0 && baseHRV > 1 {
                snap.stress.hrvBaselineDeltaPercent = Int(((snap.stress.hrvSDNNMs - baseHRV) / baseHRV * 100.0).rounded())
            }
        }
        if let l7 = patch.watchDaily7Loads, l7.count == 7 {
            snap.realDaily7Loads = l7
        }
        if let c28 = patch.watchChronic28Load {
            snap.realChronic28Load = c28
        }

        if appliedWatchDailyMetric {
            snap.lastWatchMetricSyncAt = now
        }
        dailySnapshot = snap

        // 6) 严格仅保留手表直拉睡眠历史（绝不混入或保留 Apple 健康回读记录），按会话标识/重叠无损合并
        if !watchNights.isEmpty {
            let previousSelectedKey = sleepNights.first(where: { $0.id == selectedSleepNightID })?.stableSessionKey
            let preservedExisting = sleepNights.filter { existing in
                guard existing.source == .watchOriginal || existing.source == .watchRefined else { return false }
                return !watchNights.contains { w in
                    (!existing.stableSessionKey.isEmpty && existing.stableSessionKey == w.stableSessionKey)
                        || HealthSignalRefinementEngine.areSameSleepSession(
                            bedA: existing.bedTime.timeIntervalSince1970,
                            wakeA: existing.wakeTime.timeIntervalSince1970,
                            bedB: w.bedTime.timeIntervalSince1970,
                            wakeB: w.wakeTime.timeIntervalSince1970
                        )
                }
            }
            var combined = watchNights + preservedExisting
            combined.sort { lhs, rhs in
                if lhs.wakeTime != rhs.wakeTime { return lhs.wakeTime > rhs.wakeTime }
                return lhs.bedTime > rhs.bedTime
            }
            sleepNights = combined
            if let prevKey = previousSelectedKey,
               let match = combined.first(where: { $0.stableSessionKey == prevKey }) {
                selectedSleepNightID = match.id
            } else {
                selectedSleepNightID = nil
            }
        } else {
            // 清除历史可能残留的 .appleHealth / .demoPreview 条目，仅保留纯手表睡眠
            sleepNights = sleepNights.filter { $0.source == .watchOriginal || $0.source == .watchRefined }
        }

        // 7) R2-08 修复：严格分离最近一次传输结果与归档解析状态，跨午夜离线重算绝不抹除已记录的传输失败！
        let unsupportedVersionsToShow = Array(Set(report.unsupportedSleepVersions + report.unsupportedActivityLabels)).sorted()
        if transferWasAborted {
            lastTransferFailureReason = "本次 0053 文件同步被中断或断开"
            sleepSyncStatus = .failed(reason: "本次 0053 文件同步被中断或断开（当前仍保留此前已归档数据）")
        } else if let tr = transferReport {
            if tr.isPartialFailure {
                let reason = "0053 拉取部分失败（未取得 \(tr.skippedOrFailedFiles.count) / 列表失败 \(tr.listFailures) / 落盘失败 \(tr.storageFailures)）"
                lastTransferFailureReason = reason
                sleepSyncStatus = .failed(reason: reason)
            } else {
                if ble.connectionPhase.isEncryptedReady {
                    lastTransferFailureReason = nil
                }
                if !watchNights.isEmpty {
                    let latestLabel = activeSleepNight?.formattedDuration ?? watchNights[0].formattedDuration
                    sleepSyncStatus = .synced(nightCount: sleepNights.count, latestLabel: latestLabel)
                } else if !unsupportedVersionsToShow.isEmpty {
                    sleepSyncStatus = .unsupportedFormat(versions: unsupportedVersionsToShow)
                } else if report.parsedFileCount > 0 || report.partialFileCount > 0 {
                    sleepSyncStatus = .noSleepFilesOnWatch(
                        hint: "已解析 \(report.parsedFileCount + report.partialFileCount) 份手表文件，但未包含睡眠记录。提示：若「小米运动健康」刚同步过，手表可能已清空已上传睡眠缓存。"
                    )
                } else if report.corruptedFileCount > 0 {
                    sleepSyncStatus = .failed(reason: "已拉取 \(report.corruptedFileCount) 份手表文件但解析异常（详见异常诊断）")
                }
            }
        } else {
            // 纯离线重算（无本次 transferReport）：保留现有 lastTransferFailureReason，仅刷新归档层状态
            if !watchNights.isEmpty {
                let latestLabel = activeSleepNight?.formattedDuration ?? watchNights[0].formattedDuration
                sleepSyncStatus = .synced(nightCount: sleepNights.count, latestLabel: latestLabel)
            } else if !unsupportedVersionsToShow.isEmpty {
                sleepSyncStatus = .unsupportedFormat(versions: unsupportedVersionsToShow)
            } else if report.parsedFileCount > 0 || report.partialFileCount > 0 {
                sleepSyncStatus = .noSleepFilesOnWatch(
                    hint: "已解析 \(report.parsedFileCount + report.partialFileCount) 份手表文件，但未包含睡眠记录。提示：若「小米运动健康」刚同步过，手表可能已清空已上传睡眠缓存。"
                )
            } else if report.corruptedFileCount > 0 {
                sleepSyncStatus = .failed(reason: "本地归档中 \(report.corruptedFileCount) 份手表文件解析异常（详见异常诊断）")
            }
        }

        if appliedWatchDailyMetric || !watchNights.isEmpty {
            healthDataSource = ble.connectionPhase.isEncryptedReady ? .watchBLELive : .watchCached
            let nowStr = Self.shortTimeFormatter.string(from: now)
            lastSyncText = "原始精算 \(nowStr) · \(report.badgeSummary)"
        }

        persistHealthCache()

        appendLog(.info, "[精算引擎] 完整 \(report.parsedFileCount) / 部分 \(report.partialFileCount) / 未支持 \(report.unsupportedFileCount) / 异常 \(report.corruptedFileCount) · 睡眠 \(watchNights.count) 段 · \(report.badgeSummary)")
        if !report.corruptedFileDetails.isEmpty {
            let maxLogged = 6
            let preview = report.corruptedFileDetails.prefix(maxLogged).joined(separator: " | ")
            let moreSuffix = report.corruptedFileDetails.count > maxLogged
                ? " …另 \(report.corruptedFileDetails.count - maxLogged) 份"
                : ""
            appendLog(.warn, "[精算异常明细] \(preview)\(moreSuffix)")
        }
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
            "真表表盘数: \(ble.installedWatchfaces.count) | 就绪通道: \(ble.availableWriteChannels.map(\.shortLabel).joined(separator: ", ")) | 0053状态: \(ble.activityChannelState)",
            "0053 诊断: \(lastTransferDiscoveredSummary ?? "尚未拉取") | 本地原始归档: \(rawArchive.entries.count) 条 | 睡眠状态: \(sleepSyncStatus.titleText)",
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

    // MARK: - Local Persistence (Atomic Health Cache + Preferences)

    private struct PersistedHealthCache: Codable {
        let version: Int
        let savedAt: Date
        let healthDataSource: HealthDataSource
        let dailySnapshot: DailyHealthSnapshot
        let sleepNights: [SleepNightSummary]
        let lastSyncText: String
    }

    nonisolated private static var healthCacheFileURL: URL {
        let fm = FileManager.default
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fm.temporaryDirectory
        let dir = base.appendingPathComponent("GlacierWatch", isDirectory: true)
        if !fm.fileExists(atPath: dir.path) {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir.appendingPathComponent("health_cache_v1.json")
    }

    private func loadPersistedHealthCache() {
        let url = Self.healthCacheFileURL
        guard let data = try? Data(contentsOf: url),
              let cache = try? JSONDecoder().decode(PersistedHealthCache.self, from: data),
              (cache.version == 1 || cache.version == 2) else {
            return
        }

        var loadedSnap = cache.dailySnapshot
        let rolledOver = loadedSnap.rollOverDayIfNeeded(now: Date())
        let isLegacyV1Cache = (cache.version == 1)
        // 严格只保留手表直拉数据：清除旧版本曾从 Apple 健康回读并缓存的睡眠与非手表体征字段
        if !loadedSnap.hasRealSteps { loadedSnap.todaySteps = 0 }
        if !loadedSnap.hasWatchCalories { loadedSnap.activeCalories = 0 }
        if !loadedSnap.hasRealDistance { loadedSnap.distanceKm = 0 }
        if !loadedSnap.hasWatchStandHours { loadedSnap.standHours = 0 }
        if !loadedSnap.hasRealHeartRate {
            loadedSnap.currentHeartRate = 0
            loadedSnap.heartRateHistory = []
        }
        if !loadedSnap.hasWatchRestingHR { loadedSnap.restingHeartRate = 0 }
        if !loadedSnap.hasRealSpO2 {
            loadedSnap.latestSpO2 = 0
            loadedSnap.minSpO2 = 0
            loadedSnap.maxSpO2 = 0
        }
        if !loadedSnap.hasRealWatchHRV {
            loadedSnap.stress.hrvSDNNMs = 0
            loadedSnap.stress.hrvBaselineDeltaPercent = 0
        }
        // v1 旧缓存可能含有从 Apple 健康回读的基线与运动记录，升级至 v2 时一次性净化；v2 缓存中保留纯手表 28 天聚合基线！
        let hadLegacyHKFields = isLegacyV1Cache && (
            loadedSnap.hasAnyHealthKitMetric
                || loadedSnap.baselineRestingHR != nil
                || loadedSnap.baselineHRVMs != nil
                || loadedSnap.realDaily7Loads != nil
                || loadedSnap.realChronic28Load != nil
                || loadedSnap.hasRealWorkout
                || loadedSnap.latestWorkout.activeCalories > 0
                || loadedSnap.latestWorkout.distanceMeters > 0
                || loadedSnap.stress.hrvBaselineDeltaPercent != 0
        )
        if isLegacyV1Cache {
            loadedSnap.stress.hrvBaselineDeltaPercent = 0
            loadedSnap.baselineRestingHR = nil
            loadedSnap.baselineHRVMs = nil
            loadedSnap.realDaily7Loads = nil
            loadedSnap.realChronic28Load = nil
            loadedSnap.latestWorkout = DailyHealthSnapshot.empty().latestWorkout
            loadedSnap.hasRealWorkout = false
        }
        if !loadedSnap.hasWatchVO2Max {
            loadedSnap.vo2Max = 0
            loadedSnap.maximalMET = 0
        }
        loadedSnap.hasAnyHealthKitMetric = false

        let watchOnlyNights = cache.sleepNights.filter { $0.source == .watchOriginal || $0.source == .watchRefined }

        dailySnapshot = loadedSnap
        sleepNights = watchOnlyNights

        let hasAnyWatchSource = loadedSnap.hasAnyRealWatchMetric || !watchOnlyNights.isEmpty
        if hasAnyWatchSource {
            healthDataSource = .watchCached
            lastSyncText = rolledOver ? "新的一天已清零 · 等待同步手表" : cache.lastSyncText
        } else {
            healthDataSource = .emptyWaitingSync
            lastSyncText = "点击「一键同步手表」拉取真机数据"
        }

        if let latest = activeSleepNight {
            sleepSyncStatus = .synced(nightCount: watchOnlyNights.count, latestLabel: latest.formattedDuration)
        }
        // 若由 v1 升级或清除了旧版 Apple 健康缓存条目，立即写回 v2 纯手表本地缓存
        if isLegacyV1Cache || watchOnlyNights.count != cache.sleepNights.count || hadLegacyHKFields || cache.healthDataSource == .appleHealthHistory {
            persistHealthCache()
        }
    }

    /// P2-13 修复：在专用串行后台队列合并落盘不可变快照（v2 纯手表格式），不阻塞主线程，且显式记录写入错误
    private func persistHealthCache() {
        let watchOnlyNights = sleepNights.filter { $0.source == .watchOriginal || $0.source == .watchRefined }
        let snapshot = PersistedHealthCache(
            version: 2,
            savedAt: Date(),
            healthDataSource: healthDataSource,
            dailySnapshot: dailySnapshot,
            sleepNights: watchOnlyNights,
            lastSyncText: lastSyncText
        )
        pendingCacheSnapshot = snapshot
        guard !cacheFlushScheduled else { return }
        cacheFlushScheduled = true

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            self?.flushPendingHealthCacheNow()
        }
    }

    private func flushPendingHealthCacheNow() {
        cacheFlushScheduled = false
        guard let latest = pendingCacheSnapshot else { return }
        pendingCacheSnapshot = nil
        var bgTaskID: UIBackgroundTaskIdentifier = .invalid
        let endBgTaskOnMain: () -> Void = {
            if bgTaskID != .invalid {
                let id = bgTaskID
                bgTaskID = .invalid
                UIApplication.shared.endBackgroundTask(id)
            }
        }
        bgTaskID = UIApplication.shared.beginBackgroundTask(withName: "GlacierWatch.HealthCacheFlush") {
            DispatchQueue.main.async { endBgTaskOnMain() }
        }
        cacheWriteQueue.async { [weak self] in
            defer {
                DispatchQueue.main.async { endBgTaskOnMain() }
            }
            do {
                let targetURL = Self.healthCacheFileURL
                let data = try JSONEncoder().encode(latest)
                try data.write(to: targetURL, options: .atomic)
            } catch {
                Task { @MainActor [weak self] in
                    self?.appendLog(.warn, "[本地缓存] 健康快照落盘失败：\(error.localizedDescription)")
                }
            }
        }
    }

    private func loadPersistedState() {
        let ud = UserDefaults.standard
        if let raw = ud.string(forKey: DefaultsKey.watchFace), let wf = WatchFaceStyle(rawValue: raw) { selectedWatchFace = wf }
        if let data = ud.data(forKey: DefaultsKey.settings), let d = try? JSONDecoder().decode(WatchSettings.self, from: data) { settings = d }
        let syncedFromWatch = ud.bool(forKey: DefaultsKey.alarmsSyncedFromWatch)
        if syncedFromWatch,
           let data = ud.data(forKey: DefaultsKey.alarms),
           let d = try? JSONDecoder().decode([WatchAlarm].self, from: data) {
            alarms = d
        } else {
            alarms = []
            ud.removeObject(forKey: DefaultsKey.alarms)
        }
        if let data = ud.data(forKey: DefaultsKey.appRules), let d = try? JSONDecoder().decode([NotificationAppRule].self, from: data), !d.isEmpty { appNotificationRules = d }
        if let data = ud.data(forKey: DefaultsKey.stageMapping), let d = try? JSONDecoder().decode(SleepStageEnumMapping.self, from: data) { stageMapping = d }
        if ud.object(forKey: DefaultsKey.appearance) != nil {
            let mode = ud.integer(forKey: DefaultsKey.appearance)
            forceDarkMode = mode == 0 ? nil : (mode == 2)
        }
        let savedSyncTS = ud.double(forKey: DefaultsKey.last0053SyncAt)
        if savedSyncTS > 0 {
            lastSuccessful0053SyncAt = Date(timeIntervalSince1970: savedSyncTS)
        }
        loadPersistedHealthCache()
        loadPersistedPendingHealthKitUploadQueue()
    }

    private func persistWatchFace() { UserDefaults.standard.set(selectedWatchFace.rawValue, forKey: DefaultsKey.watchFace) }
    private func persistSettings() { if let d = try? JSONEncoder().encode(settings) { UserDefaults.standard.set(d, forKey: DefaultsKey.settings) } }
    private func persistAlarms() {
        guard UserDefaults.standard.bool(forKey: DefaultsKey.alarmsSyncedFromWatch) else {
            UserDefaults.standard.removeObject(forKey: DefaultsKey.alarms)
            return
        }
        if let d = try? JSONEncoder().encode(alarms) {
            UserDefaults.standard.set(d, forKey: DefaultsKey.alarms)
        }
    }
    private func persistAppRules() { if let d = try? JSONEncoder().encode(appNotificationRules) { UserDefaults.standard.set(d, forKey: DefaultsKey.appRules) } }
    private func persistStageMapping() { if let d = try? JSONEncoder().encode(stageMapping) { UserDefaults.standard.set(d, forKey: DefaultsKey.stageMapping) } }
    private func persistAppearance() {
        let code = forceDarkMode == nil ? 0 : (forceDarkMode == false ? 1 : 2)
        UserDefaults.standard.set(code, forKey: DefaultsKey.appearance)
    }
}
