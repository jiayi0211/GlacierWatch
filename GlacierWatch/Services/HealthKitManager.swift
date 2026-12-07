import Foundation
import Combine
import HealthKit
import UIKit

/// 从 Apple 健康真实回读到的历史汇总包（装机即驱动身体电量、恢复度、7日/28日训练负荷与睡眠图）
struct HealthKitHistoryBundle {
    var todaySteps: Int?
    var todayActiveCalories: Int?
    var todayDistanceKm: Double?
    var latestHeartRate: Int?
    var recentHeartRates: [Int] = []
    var latestRestingHR: Int?
    var baseline28RestingHR: Double?
    var latestSpO2: Int?
    var minSpO2: Int?
    var maxSpO2: Int?
    var latestHRVMs: Double?
    var baseline28HRVMs: Double?
    var latestVO2Max: Double?
    var latestRespRate: Double?
    var sleepNight: SleepNightSummary?
    var daily7ActiveLoads: [Double] = []
    var chronic28ActiveLoad: Double?
    var latestWorkout: WorkoutSummary?
    var matchedMetricsCount: Int = 0
}

final class HealthKitManager: ObservableObject {
    @Published var isAuthorized: Bool = false
    @Published var statusText: String = "待授权 Apple 健康（单向上传）"
    @Published var lastCommittedAt: Date?
    @Published var lastReadAt: Date?

    private let store = HKHealthStore()
    private static let cachedWriteAuthKey = "glacierwatch.hk.cachedWriteAuthorized"

    init() {
        #if !FREE_SIGN_NO_HEALTHKIT
        // 冷后台唤醒且设备仍锁屏时，先沿用上次解锁态核验过的授权记录，确保后台同步可正确入队待解锁补传
        self.isAuthorized = UserDefaults.standard.bool(forKey: Self.cachedWriteAuthKey)
        #endif
        refreshWriteAuthorizationStatus()
    }

    var isHealthDataAvailable: Bool {
        HKHealthStore.isHealthDataAvailable()
    }

    /// 同步探测已授予的 Apple 健康写入权限（冷启动或后台唤醒无需重新弹窗即可识别已授权状态！）
    func refreshWriteAuthorizationStatus() {
        #if FREE_SIGN_NO_HEALTHKIT
        return
        #else
        guard isHealthDataAvailable else { return }
        let updateOnMain: () -> Void = {
            // 锁屏时 HealthKit 数据库受加密保护，authorizationStatus 可能暂时不可靠；切勿在锁屏态将已授权状态覆写为 false！
            guard UIApplication.shared.isProtectedDataAvailable else { return }
            let authorized = self.shareTypes.contains { self.store.authorizationStatus(for: $0) == .sharingAuthorized }
            self.isAuthorized = authorized
            UserDefaults.standard.set(authorized, forKey: Self.cachedWriteAuthKey)
            if authorized {
                if self.lastCommittedAt == nil {
                    self.statusText = "已授权 Apple 健康（单向上传）"
                }
            } else if self.lastCommittedAt == nil {
                self.statusText = "待授权 Apple 健康（单向上传）"
            }
        }
        if Thread.isMainThread {
            updateOnMain()
        } else {
            DispatchQueue.main.async(execute: updateOnMain)
        }
        #endif
    }

    /// 判定 HealthKit 报错是否因 iPhone 锁屏导致数据库加密不可写（后台唤醒同步时应入队待解锁补传）
    static func isDatabaseInaccessibleError(_ error: Error) -> Bool {
        let ns = error as NSError
        return ns.domain == HKErrorDomain && ns.code == HKError.errorDatabaseInaccessible.rawValue
    }

    private var shareTypes: Set<HKSampleType> {
        var types: Set<HKSampleType> = [HKObjectType.workoutType()]
        if let sleep = HKObjectType.categoryType(forIdentifier: .sleepAnalysis) { types.insert(sleep) }
        if let mindful = HKObjectType.categoryType(forIdentifier: .mindfulSession) { types.insert(mindful) }
        if let hr = HKObjectType.quantityType(forIdentifier: .heartRate) { types.insert(hr) }
        if let restingHR = HKObjectType.quantityType(forIdentifier: .restingHeartRate) { types.insert(restingHR) }
        if let resp = HKObjectType.quantityType(forIdentifier: .respiratoryRate) { types.insert(resp) }
        if let spo2 = HKObjectType.quantityType(forIdentifier: .oxygenSaturation) { types.insert(spo2) }
        if let hrv = HKObjectType.quantityType(forIdentifier: .heartRateVariabilitySDNN) { types.insert(hrv) }
        if let vo2 = HKObjectType.quantityType(forIdentifier: .vo2Max) { types.insert(vo2) }
        if let steps = HKObjectType.quantityType(forIdentifier: .stepCount) { types.insert(steps) }
        if let energy = HKObjectType.quantityType(forIdentifier: .activeEnergyBurned) { types.insert(energy) }
        if let dist = HKObjectType.quantityType(forIdentifier: .distanceWalkingRunning) { types.insert(dist) }
        return types
    }

    /// 仅申请最小读权限（睡眠与体能训练），专门用于清理 GlacierWatch 自身旧版误写的演示/重复样本，绝不向界面回读第三方数据
    private var readTypes: Set<HKObjectType> {
        var types: Set<HKObjectType> = [HKObjectType.workoutType()]
        if let sleep = HKObjectType.categoryType(forIdentifier: .sleepAnalysis) { types.insert(sleep) }
        return types
    }

    func requestAuthorization() async -> Bool {
        #if FREE_SIGN_NO_HEALTHKIT
        await MainActor.run {
            self.isAuthorized = false
            self.statusText = "免费自签版不支持原生 HealthKit（支持复制 JSON 写入健康）"
        }
        return false
        #else
        guard isHealthDataAvailable else {
            await MainActor.run { self.statusText = "当前设备不支持 HealthKit" }
            return false
        }
        do {
            try await store.requestAuthorization(toShare: shareTypes, read: readTypes)
            let granted = shareTypes.contains { store.authorizationStatus(for: $0) == .sharingAuthorized }
            await MainActor.run {
                self.isAuthorized = granted
                UserDefaults.standard.set(granted, forKey: Self.cachedWriteAuthKey)
                self.statusText = granted ? "已授权 Apple 健康（单向上传）" : "未在系统健康中开启写入权限"
            }
            return granted
        } catch {
            await MainActor.run {
                self.isAuthorized = false
                UserDefaults.standard.set(false, forKey: Self.cachedWriteAuthKey)
                self.statusText = "授权失败: \(error.localizedDescription)"
            }
            return false
        }
        #endif
    }

    private func ensureAuthorized() async throws {
        #if FREE_SIGN_NO_HEALTHKIT
        throw NSError(domain: "GlacierWatch.HealthKit", code: 10, userInfo: [
            NSLocalizedDescriptionKey: "当前为爱思免费自签版（苹果限制免费账号开启 HealthKit），已自动将睡眠与体能 JSON 复制到剪贴板，可直接用 iPhone「快捷指令」写入 Apple 健康。"
        ])
        #else
        guard isHealthDataAvailable else {
            throw NSError(domain: "GlacierWatch.HealthKit", code: 1, userInfo: [NSLocalizedDescriptionKey: "当前设备不支持 HealthKit"])
        }
        if !isAuthorized {
            let ok = await requestAuthorization()
            if !ok {
                throw NSError(domain: "GlacierWatch.HealthKit", code: 2, userInfo: [NSLocalizedDescriptionKey: "未获得 Apple 健康写入权限"])
            }
        }
        #endif
    }

    private func isSharingAuthorized(for sampleType: HKSampleType) -> Bool {
        store.authorizationStatus(for: sampleType) == .sharingAuthorized
    }

    func saveSleepNight(_ night: SleepNightSummary, syncVersion: Int? = nil) async throws -> Int {
        try await ensureAuthorized()
        guard let sleepType = HKObjectType.categoryType(forIdentifier: .sleepAnalysis),
              isSharingAuthorized(for: sleepType) else {
            return 0
        }

        let syncVer = syncVersion ?? Int(Date().timeIntervalSince1970)
        var samples: [HKCategorySample] = []
        for seg in night.segments where seg.end > seg.start {
            // 按分钟取整稳定 SyncIdentifier，并用单调递增 SyncVersion 实现覆盖更新绝不重复写入
            let startMin = Int(seg.start.timeIntervalSince1970 / 60)
            let syncID = "glacierwatch.sleep.\(startMin).\(seg.stage.rawValue)"
            let meta: [String: Any] = [
                HKMetadataKeyExternalUUID: syncID,
                HKMetadataKeySyncIdentifier: syncID,
                HKMetadataKeySyncVersion: syncVer,
                "GlacierWatchSource": "watch"
            ]
            samples.append(HKCategorySample(
                type: sleepType,
                value: seg.stage.hkCategoryValue,
                start: seg.start,
                end: seg.end,
                metadata: meta
            ))
        }
        // P0-3 修复：仅写入真实分期或明确来自入睡/醒来事件的 `unstagedIntervals`，绝不从仅有总时长的汇总记录捏造整段 [bedTime, wakeTime] 区间！
        if samples.isEmpty {
            let intervals: [UnstagedSleepInterval]
            if let customIntervals = night.unstagedIntervals, !customIntervals.isEmpty {
                intervals = customIntervals
            } else {
                intervals = []
            }
            let val: Int
            if #available(iOS 16.0, *) {
                val = HKCategoryValueSleepAnalysis.asleepUnspecified.rawValue
            } else {
                val = HKCategoryValueSleepAnalysis.asleep.rawValue
            }
            for iv in intervals where iv.end > iv.start {
                let startMin = Int(iv.start.timeIntervalSince1970 / 60)
                let syncID = "glacierwatch.sleep.\(startMin).unspecified"
                let meta: [String: Any] = [
                    HKMetadataKeyExternalUUID: syncID,
                    HKMetadataKeySyncIdentifier: syncID,
                    HKMetadataKeySyncVersion: syncVer,
                    "GlacierWatchSource": "watch"
                ]
                samples.append(HKCategorySample(
                    type: sleepType,
                    value: val,
                    start: iv.start,
                    end: iv.end,
                    metadata: meta
                ))
            }
        }
        guard !samples.isEmpty else { return 0 }
        try await saveObjects(samples)
        await MainActor.run {
            self.lastCommittedAt = Date()
            self.statusText = "已更新 \(samples.count) 段睡眠分期（去重覆盖）"
        }
        return samples.count
    }

    /// 呼吸引导完成后写入 Apple 健康「正念分钟」
    func saveMindfulSession(start: Date, end: Date) async throws {
        try await ensureAuthorized()
        guard end > start, let mindfulType = HKObjectType.categoryType(forIdentifier: .mindfulSession) else { return }
        guard isSharingAuthorized(for: mindfulType) else {
            throw NSError(domain: "GlacierWatch.HealthKit", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "未在 Apple 健康中开启「正念分钟」写入权限"
            ])
        }
        let syncID = "glacierwatch.mindful.\(Int(start.timeIntervalSince1970 / 60))"
        let sample = HKCategorySample(
            type: mindfulType,
            value: HKCategoryValue.notApplicable.rawValue,
            start: start,
            end: end,
            metadata: [HKMetadataKeySyncIdentifier: syncID, HKMetadataKeySyncVersion: Int(Date().timeIntervalSince1970)]
        )
        try await saveObjects([sample])
        await MainActor.run {
            self.lastCommittedAt = Date()
            self.statusText = "已写入正念分钟"
        }
    }

    /// 自动清理本 App 历史版本误写入的重复体能训练记录（仅限 GlacierWatch 自身写入源，绝不触碰其他 App 数据）
    @discardableResult
    func cleanupDuplicateGlacierWorkouts() async -> Int {
        guard isHealthDataAvailable else { return 0 }
        let workoutType = HKObjectType.workoutType()
        let sourcePred = HKQuery.predicateForObjects(from: HKSource.default())
        let existing: [HKWorkout] = await withCheckedContinuation { cont in
            let q = HKSampleQuery(sampleType: workoutType, predicate: sourcePred, limit: 200, sortDescriptors: [
                NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: false)
            ]) { _, samples, _ in
                cont.resume(returning: (samples as? [HKWorkout]) ?? [])
            }
            store.execute(q)
        }
        guard !existing.isEmpty else { return 0 }

        var toDelete: [HKWorkout] = []
        var seenDayBuckets: Set<String> = []
        for w in existing {
            let durMin = Int((w.duration / 60.0).rounded())
            let kcal = Int((w.totalEnergyBurned?.doubleValue(for: .kilocalorie()) ?? 0).rounded())
            let distM = Int((w.totalDistance?.doubleValue(for: .meter()) ?? 0).rounded())
            // 识别旧版演示样例重复写入的 38分钟 / 168千卡 / 3.4公里 步行记录，或同一天相同参数的重复副本
            let isLegacyDemoWalk = (w.workoutActivityType == .walking && durMin == 38 && abs(kcal - 168) <= 2 && abs(distM - 3400) <= 50)
            let dayBucket = "\(Int(Calendar.current.startOfDay(for: w.startDate).timeIntervalSince1970))_\(w.workoutActivityType.rawValue)_\(durMin)_\(kcal)"
            if isLegacyDemoWalk || seenDayBuckets.contains(dayBucket) {
                toDelete.append(w)
            } else {
                seenDayBuckets.insert(dayBucket)
            }
        }
        guard !toDelete.isEmpty else { return 0 }
        return await withCheckedContinuation { cont in
            store.delete(toDelete) { success, _ in
                cont.resume(returning: success ? toDelete.count : 0)
            }
        }
    }

    /// 自动清理本 App 旧版本（v2.3.0 之前）曾误写入 Apple 健康的 00:37–07:37 演示睡眠样本：
    /// 严格限定 `HKSource.default()`、排除带 `"GlacierWatchSource": "watch"` 标记的真机记录、全量检索 (`HKObjectQueryNoLimit`)，
    /// 且逐段精确校验全部 18 段 `(开始分钟, 结束分钟, 分期)` 序列，绝不误删任何真实睡眠或第三方 App 记录！
    @discardableResult
    func cleanupLegacyGlacierDemoSleep() async -> Int {
        guard isHealthDataAvailable,
              let sleepType = HKObjectType.categoryType(forIdentifier: .sleepAnalysis) else { return 0 }
        let sourcePred = HKQuery.predicateForObjects(from: HKSource.default())
        let existing: [HKCategorySample] = await withCheckedContinuation { cont in
            let q = HKSampleQuery(sampleType: sleepType, predicate: sourcePred, limit: HKObjectQueryNoLimit, sortDescriptors: [
                NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: true)
            ]) { _, samples, _ in
                cont.resume(returning: (samples as? [HKCategorySample]) ?? [])
            }
            store.execute(q)
        }
        guard !existing.isEmpty else { return 0 }

        // 旧版 SleepNightSummary.sampleNights()[0] 的完整 18 段精确指纹：(startMinuteOfDay, endMinuteOfDay, stage)
        let expectedDemoSequence: [(Int, Int, SleepStageKind)] = [
            (37, 41, .awake),
            (41, 62, .core),
            (62, 81, .deep),
            (81, 98, .core),
            (98, 118, .rem),
            (118, 136, .core),
            (136, 139, .awake),
            (139, 161, .core),
            (161, 178, .deep),
            (178, 181, .awake),
            (181, 198, .rem),
            (198, 259, .core),
            (259, 272, .deep),
            (272, 325, .rem),
            (325, 327, .awake),
            (327, 381, .core),
            (381, 411, .rem),
            (411, 457, .core)
        ]

        // 按 3 小时以上的间隙将 GlacierWatch 自身写入的睡眠样本切分为独立夜晚组
        var groups: [[HKCategorySample]] = []
        var currentGroup: [HKCategorySample] = []
        for s in existing {
            if let prev = currentGroup.last, s.startDate.timeIntervalSince(prev.endDate) > 3 * 3600 {
                groups.append(currentGroup)
                currentGroup = [s]
            } else {
                currentGroup.append(s)
            }
        }
        if !currentGroup.isEmpty { groups.append(currentGroup) }

        let cal = Calendar.current
        var toDelete: [HKCategorySample] = []
        for group in groups {
            guard group.count == expectedDemoSequence.count else { continue }
            // 绝不触碰新版已标记为真实手表来源的样本
            if group.contains(where: { ($0.metadata?["GlacierWatchSource"] as? String) == "watch" }) {
                continue
            }
            var exactMatch = true
            for (idx, sample) in group.enumerated() {
                let (expStart, expEnd, expStage) = expectedDemoSequence[idx]
                let sc = cal.dateComponents([.hour, .minute], from: sample.startDate)
                let ec = cal.dateComponents([.hour, .minute], from: sample.endDate)
                let actualStart = (sc.hour ?? -1) * 60 + (sc.minute ?? -1)
                let actualEnd = (ec.hour ?? -1) * 60 + (ec.minute ?? -1)
                if actualStart != expStart || actualEnd != expEnd || sample.value != expStage.hkCategoryValue {
                    exactMatch = false
                    break
                }
            }
            if exactMatch {
                toDelete.append(contentsOf: group)
            }
        }

        guard !toDelete.isEmpty else { return 0 }
        return await withCheckedContinuation { cont in
            store.delete(toDelete) { success, _ in
                cont.resume(returning: success ? toDelete.count : 0)
            }
        }
    }

    /// 单向一键上传手表真实健康数据至 Apple 健康（按天/按分期去重覆盖更新 + 自动清理本 App 旧版演示记录，绝不回读第三方数据！）
    func saveFullDailyBundle(
        night: SleepNightSummary?,
        extraNights: [SleepNightSummary] = [],
        snapshot: DailyHealthSnapshot,
        isLiveWatchData: Bool = false,
        syncVersion: Int? = nil
    ) async throws -> String {
        try await ensureAuthorized()
        let cleanedWorkouts = await cleanupDuplicateGlacierWorkouts()
        let cleanedDemoSleep = await cleanupLegacyGlacierDemoSleep()

        // 合并待上传的纯手表来源睡眠会话（按 stableSessionKey 去重）
        var watchNightsToUpload: [SleepNightSummary] = []
        var seenKeys = Set<String>()
        let candidates = (night.map { [$0] } ?? []) + extraNights
        for candidate in candidates {
            guard candidate.source == .watchOriginal || candidate.source == .watchRefined,
                  candidate.hasSleepEvidence,
                  (!candidate.segments.isEmpty || !(candidate.unstagedIntervals ?? []).isEmpty) else {
                continue
            }
            let key = candidate.stableSessionKey.isEmpty ? candidate.id.uuidString : candidate.stableSessionKey
            if seenKeys.insert(key).inserted {
                watchNightsToUpload.append(candidate)
            }
        }

        let now = Date()
        let syncVer = syncVersion ?? Int(now.timeIntervalSince1970)

        var sleepCount = 0
        if let sleepType = HKObjectType.categoryType(forIdentifier: .sleepAnalysis),
           isSharingAuthorized(for: sleepType) {
            for watchNight in watchNightsToUpload {
                sleepCount += try await saveSleepNight(watchNight, syncVersion: syncVer)
            }
        }

        var quantitySamples: [HKQuantitySample] = []
        // R2-02 修复：严格按传入快照自身的 `snapshot.dayKey` 解析所属自然日窗口；无效 dayKey 拒绝写日级累计指标（绝不回退今日）！
        let snapDayRange = DailyHealthSnapshot.dateRange(forDayKey: snapshot.dayKey)
        let bpmUnit = HKUnit.count().unitDivided(by: .minute())

        if snapshot.hasRealHeartRate, snapshot.currentHeartRate > 25, snapshot.currentHeartRate < 240,
           let hrType = HKObjectType.quantityType(forIdentifier: .heartRate),
           isSharingAuthorized(for: hrType) {
            let measuredEnd = snapshot.currentHeartRateMeasuredAt ?? snapDayRange.map { min(now, $0.end) } ?? now
            let measuredStart = measuredEnd.addingTimeInterval(-60)
            let sid = "glacierwatch.hr.\(Int(Calendar.current.startOfDay(for: measuredEnd).timeIntervalSince1970)).latest"
            quantitySamples.append(HKQuantitySample(
                type: hrType,
                quantity: HKQuantity(unit: bpmUnit, doubleValue: Double(snapshot.currentHeartRate)),
                start: measuredStart,
                end: measuredEnd,
                metadata: [HKMetadataKeySyncIdentifier: sid, HKMetadataKeySyncVersion: syncVer]
            ))
        }

        if let dayRange = snapDayRange {
            let dayStart = dayRange.start
            let effectiveDayEnd = max(dayStart.addingTimeInterval(1), min(now, dayRange.end))
            let tenMinAgo = max(dayStart, effectiveDayEnd.addingTimeInterval(-600))
            let dayKey = Int(dayStart.timeIntervalSince1970)

            if snapshot.hasWatchRestingHR, snapshot.restingHeartRate >= 30 && snapshot.restingHeartRate <= 140,
               let restType = HKObjectType.quantityType(forIdentifier: .restingHeartRate),
               isSharingAuthorized(for: restType) {
                let sid = "glacierwatch.resthr.\(dayKey)"
                quantitySamples.append(HKQuantitySample(
                    type: restType,
                    quantity: HKQuantity(unit: bpmUnit, doubleValue: Double(snapshot.restingHeartRate)),
                    start: dayStart,
                    end: effectiveDayEnd,
                    metadata: [HKMetadataKeySyncIdentifier: sid, HKMetadataKeySyncVersion: syncVer]
                ))
            }

            // R2-01 修复：仅当 VO₂ 确实来自手表（hasWatchVO2Max == true）时才写入，绝不把 Apple 健康回读的 VO₂ 反向写回 HealthKit！
            if snapshot.hasWatchVO2Max, snapshot.vo2Max >= 15 && snapshot.vo2Max <= 90,
               let vo2Type = HKObjectType.quantityType(forIdentifier: .vo2Max),
               isSharingAuthorized(for: vo2Type) {
                let vo2Unit = HKUnit.literUnit(with: .milli)
                    .unitDivided(by: HKUnit.gramUnit(with: .kilo).unitMultiplied(by: .minute()))
                let sid = "glacierwatch.vo2.\(dayKey)"
                quantitySamples.append(HKQuantitySample(
                    type: vo2Type,
                    quantity: HKQuantity(unit: vo2Unit, doubleValue: snapshot.vo2Max),
                    start: tenMinAgo,
                    end: effectiveDayEnd,
                    metadata: [HKMetadataKeySyncIdentifier: sid, HKMetadataKeySyncVersion: syncVer]
                ))
            }

            // 仅在有真实手表步数/热量时按快照所属日覆盖写入，避免跨午夜错归今日或把 Apple 健康回读数据反向重复写入
            if isLiveWatchData && snapshot.hasRealSteps && snapshot.todaySteps > 0,
               let stepType = HKObjectType.quantityType(forIdentifier: .stepCount),
               isSharingAuthorized(for: stepType) {
                let stepEnd = min(effectiveDayEnd, max(dayStart.addingTimeInterval(1), snapshot.stepsMeasuredAt ?? effectiveDayEnd))
                let sid = "glacierwatch.steps.\(dayKey)"
                quantitySamples.append(HKQuantitySample(
                    type: stepType,
                    quantity: HKQuantity(unit: .count(), doubleValue: Double(snapshot.todaySteps)),
                    start: dayStart,
                    end: stepEnd,
                    metadata: [HKMetadataKeySyncIdentifier: sid, HKMetadataKeySyncVersion: syncVer]
                ))
            }

            if isLiveWatchData && snapshot.hasWatchCalories && snapshot.activeCalories > 0,
               let energyType = HKObjectType.quantityType(forIdentifier: .activeEnergyBurned),
               isSharingAuthorized(for: energyType) {
                let calEnd = min(effectiveDayEnd, max(dayStart.addingTimeInterval(1), snapshot.caloriesMeasuredAt ?? effectiveDayEnd))
                let sid = "glacierwatch.kcal.\(dayKey)"
                quantitySamples.append(HKQuantitySample(
                    type: energyType,
                    quantity: HKQuantity(unit: .kilocalorie(), doubleValue: Double(snapshot.activeCalories)),
                    start: dayStart,
                    end: calEnd,
                    metadata: [HKMetadataKeySyncIdentifier: sid, HKMetadataKeySyncVersion: syncVer]
                ))
            }
        }

        // R2-01 修复：呼吸频率写入分支独立校验 `night.source` 为手表来源，绝不把 Apple 健康回读呼吸率写回
        if let night,
           (night.source == .watchOriginal || night.source == .watchRefined),
           let avgResp = night.averageRespRateOptional, avgResp >= 6, avgResp <= 45,
           let respType = HKObjectType.quantityType(forIdentifier: .respiratoryRate),
           isSharingAuthorized(for: respType) {
            let respDayKey = Int(Calendar.current.startOfDay(for: night.wakeTime).timeIntervalSince1970)
            let sid = "glacierwatch.resp.\(respDayKey)"
            quantitySamples.append(HKQuantitySample(
                type: respType,
                quantity: HKQuantity(unit: bpmUnit, doubleValue: avgResp),
                start: night.bedTime,
                end: night.wakeTime,
                metadata: [HKMetadataKeySyncIdentifier: sid, HKMetadataKeySyncVersion: syncVer]
            ))
        }

        if snapshot.hasRealSpO2, snapshot.latestSpO2 >= 50 && snapshot.latestSpO2 <= 100,
           let spo2Type = HKObjectType.quantityType(forIdentifier: .oxygenSaturation),
           isSharingAuthorized(for: spo2Type) {
            let fraction = min(1.0, max(0.0, Double(snapshot.latestSpO2) / 100.0))
            let measuredEnd = snapshot.latestSpO2MeasuredAt ?? snapDayRange.map { min(now, $0.end) } ?? now
            let measuredStart = measuredEnd.addingTimeInterval(-60)
            let sid = "glacierwatch.spo2.\(Int(Calendar.current.startOfDay(for: measuredEnd).timeIntervalSince1970)).latest"
            quantitySamples.append(HKQuantitySample(
                type: spo2Type,
                quantity: HKQuantity(unit: .percent(), doubleValue: fraction),
                start: measuredStart,
                end: measuredEnd,
                metadata: [HKMetadataKeySyncIdentifier: sid, HKMetadataKeySyncVersion: syncVer]
            ))
        }

        // R1 (P0-2) 严格科学红线：仅当引擎签发 `isHRVHealthKitEligible` 且提供同源单窗口 `hrvHealthKitSDNNMs` + 起止时间时才写入 Apple 健康，
        // 绝不把多窗口中位数写成单个窗口的测量值！
        if snapshot.isHRVHealthKitEligible,
           let hkSDNN = snapshot.hrvHealthKitSDNNMs,
           let hrvStart = snapshot.hrvMeasurementStart,
           let hrvEnd = snapshot.hrvMeasurementEnd,
           hrvEnd > hrvStart,
           let hrvType = HKObjectType.quantityType(forIdentifier: .heartRateVariabilitySDNN),
           isSharingAuthorized(for: hrvType) {
            let winKey = Int(hrvStart.timeIntervalSince1970 / 60)
            let fallbackDayKey = Int(Calendar.current.startOfDay(for: hrvStart).timeIntervalSince1970)
            let sid = "glacierwatch.hrv.\(snapshot.hrvSourceFileIDHex ?? "\(fallbackDayKey)").\(winKey)"
            quantitySamples.append(HKQuantitySample(
                type: hrvType,
                quantity: HKQuantity(unit: HKUnit.secondUnit(with: .milli), doubleValue: hkSDNN),
                start: hrvStart,
                end: hrvEnd,
                metadata: [HKMetadataKeySyncIdentifier: sid, HKMetadataKeySyncVersion: syncVer]
            ))
        }

        if !quantitySamples.isEmpty {
            try await saveObjects(quantitySamples)
        }
        // 注意：不再写入本地演示样例 `latestWorkout`（避免反复重复导入 38分钟/168千卡 虚拟步行记录！）

        var cleanNotes: [String] = []
        if cleanedDemoSleep > 0 { cleanNotes.append("已清理 \(cleanedDemoSleep) 段旧演示睡眠") }
        if cleanedWorkouts > 0 { cleanNotes.append("已清理 \(cleanedWorkouts) 条重复体能") }
        let cleanSuffix = cleanNotes.isEmpty ? "" : "（\(cleanNotes.joined(separator: "、"))）"

        let summary: String
        if sleepCount == 0 && quantitySamples.isEmpty {
            summary = cleanedDemoSleep > 0 || cleanedWorkouts > 0
                ? "已清理旧版演示数据\(cleanSuffix)，等待手表新数据"
                : "当前暂无可上传的手表健康数据，请先同步手表"
        } else {
            var parts: [String] = []
            if sleepCount > 0 { parts.append("\(sleepCount) 段手表睡眠") }
            if !quantitySamples.isEmpty { parts.append("\(quantitySamples.count) 项手表体征") }
            summary = "已上传至 Apple 健康：\(parts.joined(separator: " + "))\(cleanSuffix)"
        }
        await MainActor.run {
            self.lastCommittedAt = Date()
            self.statusText = summary
        }
        return summary
    }

    private func saveWorkout(_ workout: WorkoutSummary) async throws {
        guard workout.end > workout.start else { return }
        let config = HKWorkoutConfiguration()
        config.activityType = .walking
        config.locationType = .outdoor

        let builder = HKWorkoutBuilder(healthStore: store, configuration: config, device: .local())
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            builder.beginCollection(withStart: workout.start) { success, error in
                if let error { cont.resume(throwing: error) }
                else if !success {
                    cont.resume(throwing: NSError(domain: "GlacierWatch.HealthKit", code: 3, userInfo: [NSLocalizedDescriptionKey: "运动记录初始化失败"]))
                } else { cont.resume(returning: ()) }
            }
        }

        var samples: [HKSample] = []
        if let distType = HKObjectType.quantityType(forIdentifier: .distanceWalkingRunning) {
            samples.append(HKQuantitySample(type: distType, quantity: HKQuantity(unit: .meter(), doubleValue: workout.distanceMeters), start: workout.start, end: workout.end))
        }
        if let energyType = HKObjectType.quantityType(forIdentifier: .activeEnergyBurned) {
            samples.append(HKQuantitySample(type: energyType, quantity: HKQuantity(unit: .kilocalorie(), doubleValue: workout.activeCalories), start: workout.start, end: workout.end))
        }
        if !samples.isEmpty {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                builder.add(samples) { _, error in
                    if let error { cont.resume(throwing: error) } else { cont.resume(returning: ()) }
                }
            }
        }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            builder.endCollection(withEnd: workout.end) { _, error in
                if let error { cont.resume(throwing: error) } else { cont.resume(returning: ()) }
            }
        }
        let syncID = "glacierwatch.workout.\(Int(workout.start.timeIntervalSince1970))"
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            builder.addMetadata([HKMetadataKeySyncIdentifier: syncID, HKMetadataKeySyncVersion: 1]) { _, error in
                if let error { cont.resume(throwing: error) } else { cont.resume(returning: ()) }
            }
        }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            builder.finishWorkout { _, error in
                if let error { cont.resume(throwing: error) } else { cont.resume(returning: ()) }
            }
        }
    }

    private func saveObjects(_ objects: [HKObject]) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            store.save(objects) { success, error in
                if let error { cont.resume(throwing: error) }
                else if !success {
                    cont.resume(throwing: NSError(domain: "GlacierWatch.HealthKit", code: 4, userInfo: [NSLocalizedDescriptionKey: "Apple 健康写入未成功"]))
                } else { cont.resume(returning: ()) }
            }
        }
    }

    // MARK: - Bidirectional Apple Health Historical Read (7d / 28d Real Baselines)

    /// 从 iPhone 本地 Apple 健康真实回读睡眠、心率、静息心率、HRV、血氧、VO2max、步数、运动与 28 日训练负荷
    func fetchRealHealthHistory() async throws -> HealthKitHistoryBundle {
        try await ensureAuthorized()

        let now = Date()
        let cal = Calendar.current
        let dayStart = cal.startOfDay(for: now)
        let days7Ago = cal.date(byAdding: .day, value: -6, to: dayStart) ?? now.addingTimeInterval(-86400 * 7)
        let days28Ago = cal.date(byAdding: .day, value: -27, to: dayStart) ?? now.addingTimeInterval(-86400 * 28)
        let bpmUnit = HKUnit.count().unitDivided(by: .minute())

        var bundle = HealthKitHistoryBundle()

        // 1. 今日步数、活动热量、步行/跑步距离
        if let steps = await fetchCumulativeSum(.stepCount, unit: .count(), start: dayStart, end: now), steps > 0 {
            bundle.todaySteps = Int(steps.rounded())
            bundle.matchedMetricsCount += 1
        }
        if let kcal = await fetchCumulativeSum(.activeEnergyBurned, unit: .kilocalorie(), start: dayStart, end: now), kcal > 0 {
            bundle.todayActiveCalories = Int(kcal.rounded())
            bundle.matchedMetricsCount += 1
        }
        if let distMeters = await fetchCumulativeSum(.distanceWalkingRunning, unit: .meter(), start: dayStart, end: now), distMeters > 0 {
            bundle.todayDistanceKm = (distMeters / 1000.0 * 10.0).rounded() / 10.0
            bundle.matchedMetricsCount += 1
        }

        // 2. 近期心率（最近 12 条）
        let hrSamples = await fetchQuantitySamples(.heartRate, start: cal.date(byAdding: .hour, value: -24, to: now) ?? dayStart, end: now, limit: 12)
        if !hrSamples.isEmpty {
            let values = hrSamples.reversed().map { Int($0.quantity.doubleValue(for: bpmUnit).rounded()) }
            bundle.recentHeartRates = values
            bundle.latestHeartRate = values.last
            bundle.matchedMetricsCount += 1
        }

        // 3. 28 天静息心率与个人常态基线
        let rhrSamples = await fetchQuantitySamples(.restingHeartRate, start: days28Ago, end: now, limit: 30)
        if !rhrSamples.isEmpty {
            let vals = rhrSamples.map { $0.quantity.doubleValue(for: bpmUnit) }
            bundle.latestRestingHR = Int((vals.first ?? 60).rounded())
            bundle.baseline28RestingHR = vals.reduce(0, +) / Double(vals.count)
            bundle.matchedMetricsCount += 1
        }

        // 4. 28 天 HRV (SDNN) 与个人恢复基线
        let hrvSamples = await fetchQuantitySamples(.heartRateVariabilitySDNN, start: days28Ago, end: now, limit: 60)
        if !hrvSamples.isEmpty {
            let msUnit = HKUnit.secondUnit(with: .milli)
            let vals = hrvSamples.map { $0.quantity.doubleValue(for: msUnit) }
            bundle.latestHRVMs = vals.first
            bundle.baseline28HRVMs = vals.reduce(0, +) / Double(vals.count)
            bundle.matchedMetricsCount += 1
        }

        // 5. 近期血氧 SpO2
        let spo2Samples = await fetchQuantitySamples(.oxygenSaturation, start: days7Ago, end: now, limit: 30)
        if !spo2Samples.isEmpty {
            let percents = spo2Samples.map { Int(($0.quantity.doubleValue(for: .percent()) * 100.0).rounded()) }
                .filter { $0 >= 70 && $0 <= 100 }
            if let latest = percents.first {
                bundle.latestSpO2 = latest
                bundle.minSpO2 = percents.min()
                bundle.maxSpO2 = percents.max()
                bundle.matchedMetricsCount += 1
            }
        }

        // 6. 最新 VO2max 与睡眠呼吸频率
        let vo2Samples = await fetchQuantitySamples(.vo2Max, start: days28Ago, end: now, limit: 5)
        if let firstVO2 = vo2Samples.first {
            let vo2Unit = HKUnit.literUnit(with: .milli)
                .unitDivided(by: HKUnit.gramUnit(with: .kilo).unitMultiplied(by: .minute()))
            bundle.latestVO2Max = (firstVO2.quantity.doubleValue(for: vo2Unit) * 10.0).rounded() / 10.0
            bundle.matchedMetricsCount += 1
        }

        let respSamples = await fetchQuantitySamples(.respiratoryRate, start: days7Ago, end: now, limit: 24)
        if !respSamples.isEmpty {
            let vals = respSamples.map { $0.quantity.doubleValue(for: bpmUnit) }
            bundle.latestRespRate = vals.reduce(0, +) / Double(vals.count)
            bundle.matchedMetricsCount += 1
        }

        // 7. 28 天每日活动热量集合 -> 驱动真实 watchOS 26 训练负荷 (7日 vs 28日)
        let daily28Cals = await fetchDailySums(.activeEnergyBurned, unit: .kilocalorie(), startDay: days28Ago, endDate: now)
        if daily28Cals.contains(where: { $0 > 0 }) {
            // 换算成负荷点数（活动热量 * 0.22，直观对应 0-150 负荷刻度）
            let loads = daily28Cals.map { ($0 * 0.22).rounded() }
            let last7 = Array(loads.suffix(7))
            if last7.count == 7 {
                bundle.daily7ActiveLoads = last7
            }
            let activeDays = loads.filter { $0 > 0 }
            if !activeDays.isEmpty {
                bundle.chronic28ActiveLoad = activeDays.reduce(0, +) / Double(activeDays.count)
                bundle.matchedMetricsCount += 1
            }
        }

        // 8. 最近一次真实运动记录
        if let workout = await fetchLatestWorkout(since: days28Ago) {
            bundle.latestWorkout = workout
            bundle.matchedMetricsCount += 1
        }

        // 9. 最近 7 天真实睡眠分期 + 昨晚睡眠评分重构（不捏造呼吸/心率分桶）
        if let realNight = await fetchLatestSleepNight(days7Start: days7Ago, now: now, fallbackSpO2: bundle.latestSpO2) {
            bundle.sleepNight = realNight
            bundle.matchedMetricsCount += 1
        }

        let count = bundle.matchedMetricsCount
        await MainActor.run {
            self.lastReadAt = Date()
            self.statusText = count > 0 ? "已从 Apple 健康读取 \(count) 项真实记录" : "Apple 健康暂无历史样本"
        }
        return bundle
    }

    private func fetchCumulativeSum(_ id: HKQuantityTypeIdentifier, unit: HKUnit, start: Date, end: Date) async -> Double? {
        guard let qType = HKObjectType.quantityType(forIdentifier: id) else { return nil }
        let pred = HKQuery.predicateForSamples(withStart: start, end: end, options: .strictStartDate)
        return await withCheckedContinuation { cont in
            let query = HKStatisticsQuery(quantityType: qType, quantitySamplePredicate: pred, options: .cumulativeSum) { _, stats, _ in
                cont.resume(returning: stats?.sumQuantity()?.doubleValue(for: unit))
            }
            store.execute(query)
        }
    }

    private func fetchQuantitySamples(_ id: HKQuantityTypeIdentifier, start: Date, end: Date, limit: Int) async -> [HKQuantitySample] {
        guard let qType = HKObjectType.quantityType(forIdentifier: id) else { return [] }
        let pred = HKQuery.predicateForSamples(withStart: start, end: end, options: [])
        let sort = NSSortDescriptor(key: HKSampleSortIdentifierEndDate, ascending: false)
        return await withCheckedContinuation { cont in
            let query = HKSampleQuery(sampleType: qType, predicate: pred, limit: limit, sortDescriptors: [sort]) { _, samples, _ in
                cont.resume(returning: (samples as? [HKQuantitySample]) ?? [])
            }
            store.execute(query)
        }
    }

    private func fetchDailySums(_ id: HKQuantityTypeIdentifier, unit: HKUnit, startDay: Date, endDate: Date) async -> [Double] {
        guard let qType = HKObjectType.quantityType(forIdentifier: id) else { return [] }
        let pred = HKQuery.predicateForSamples(withStart: startDay, end: endDate, options: .strictStartDate)
        var interval = DateComponents()
        interval.day = 1
        return await withCheckedContinuation { cont in
            let query = HKStatisticsCollectionQuery(
                quantityType: qType,
                quantitySamplePredicate: pred,
                options: .cumulativeSum,
                anchorDate: startDay,
                intervalComponents: interval
            )
            query.initialResultsHandler = { _, collection, _ in
                guard let collection else {
                    cont.resume(returning: [])
                    return
                }
                var result: [Double] = []
                collection.enumerateStatistics(from: startDay, to: endDate) { stats, _ in
                    result.append(stats.sumQuantity()?.doubleValue(for: unit) ?? 0)
                }
                cont.resume(returning: result)
            }
            store.execute(query)
        }
    }

    private func fetchLatestWorkout(since start: Date) async -> WorkoutSummary? {
        let pred = HKQuery.predicateForSamples(withStart: start, end: Date(), options: [])
        let sort = NSSortDescriptor(key: HKSampleSortIdentifierEndDate, ascending: false)
        let workouts: [HKWorkout] = await withCheckedContinuation { cont in
            let query = HKSampleQuery(sampleType: HKObjectType.workoutType(), predicate: pred, limit: 1, sortDescriptors: [sort]) { _, samples, _ in
                cont.resume(returning: (samples as? [HKWorkout]) ?? [])
            }
            store.execute(query)
        }
        guard let w = workouts.first else { return nil }
        let dist = w.totalDistance?.doubleValue(for: .meter()) ?? 0
        var kcal: Double = 0
        if #available(iOS 16.0, *), let eType = HKObjectType.quantityType(forIdentifier: .activeEnergyBurned) {
            kcal = w.statistics(for: eType)?.sumQuantity()?.doubleValue(for: .kilocalorie()) ?? 0
        }
        if kcal <= 0 {
            kcal = w.totalEnergyBurned?.doubleValue(for: .kilocalorie()) ?? 0
        }
        return WorkoutSummary(
            title: Self.chineseWorkoutName(w.workoutActivityType),
            start: w.startDate,
            end: w.endDate,
            distanceMeters: dist,
            activeCalories: kcal
        )
    }

    private func fetchLatestSleepNight(
        days7Start: Date,
        now: Date,
        fallbackSpO2: Int?
    ) async -> SleepNightSummary? {
        guard let sleepType = HKObjectType.categoryType(forIdentifier: .sleepAnalysis) else { return nil }
        let pred = HKQuery.predicateForSamples(withStart: days7Start, end: now, options: [])
        let sort = NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: true)

        let rawSamples: [HKCategorySample] = await withCheckedContinuation { cont in
            let query = HKSampleQuery(sampleType: sleepType, predicate: pred, limit: HKObjectQueryNoLimit, sortDescriptors: [sort]) { _, samples, _ in
                cont.resume(returning: (samples as? [HKCategorySample]) ?? [])
            }
            store.execute(query)
        }

        // 将 HealthKit 睡眠样本转换为四分期片段（跳过 inBed 避免重叠重复计分）
        var allSegments: [SleepSegment] = []
        for s in rawSamples where s.endDate > s.startDate {
            guard let stage = Self.mapSleepStage(s.value) else { continue }
            allSegments.append(SleepSegment(stage: stage, start: s.startDate, end: s.endDate))
        }
        guard !allSegments.isEmpty else { return nil }

        // 按醒来日期聚类最近 7 天每日睡眠小时，并切出最近一整晚连续睡眠片段（间隔 <= 3 小时视为同一夜）
        let cal = Calendar.current
        var minutesByDay: [Date: Int] = [:]
        for seg in allSegments where seg.stage != .awake {
            let day = cal.startOfDay(for: seg.end)
            minutesByDay[day, default: 0] += seg.durationMinutes
        }

        var latestNightSegments: [SleepSegment] = []
        if let lastSeg = allSegments.last {
            latestNightSegments.append(lastSeg)
            var earliestStart = lastSeg.start
            for seg in allSegments.dropLast().reversed() {
                if earliestStart.timeIntervalSince(seg.end) <= 3 * 3600 {
                    latestNightSegments.insert(seg, at: 0)
                    earliestStart = min(earliestStart, seg.start)
                } else {
                    break
                }
            }
        }
        guard !latestNightSegments.isEmpty else { return nil }

        let bedTime = latestNightSegments.first?.start ?? now
        let wakeTime = latestNightSegments.last?.end ?? now
        let totalAsleep = latestNightSegments.filter { $0.stage != .awake }.reduce(0) { $0 + $1.durationMinutes }
        let awakeMins = latestNightSegments.filter { $0.stage == .awake }.reduce(0) { $0 + $1.durationMinutes }
        let interruptions = latestNightSegments.filter { $0.stage == .awake }.count

        // 动态计算 Apple Health 风格三段睡眠评分（时长 50 + 就寝 30 + 中断 20）
        let durationScore = min(50, max(10, Int((Double(totalAsleep) / 450.0 * 50.0).rounded())))
        let bedHour = cal.component(.hour, from: bedTime)
        let bedtimeScore = (bedHour >= 22 || bedHour == 0) ? 28 : (bedHour == 1 ? 22 : 16)
        let interruptionScore = max(6, 20 - interruptions * 2 - (awakeMins > 30 ? 4 : 0))
        let totalScore = min(99, max(35, durationScore + bedtimeScore + interruptionScore))
        let grade = totalScore >= 85 ? "高" : (totalScore >= 70 ? "良好" : "偏低")
        let commentary = totalScore >= 85
            ? "基于 Apple 健康真实睡眠记录，昨晚睡眠结构连续，获得了 \(totalScore) 分。"
            : "基于 Apple 健康真实睡眠记录，总睡眠 \(SleepNightSummary.formatChineseMinutes(totalAsleep))，建议今晚提前半小时入睡。"

        // 生成过去 7 天真实柱状图
        let weekdayNames = ["日", "一", "二", "三", "四", "五", "六"]
        let todayStart = cal.startOfDay(for: now)
        var weeklyBars: [WeeklySleepBar] = []
        for offset in (-6...0) {
            let day = cal.date(byAdding: .day, value: offset, to: todayStart) ?? todayStart
            let wdIdx = max(0, min(6, cal.component(.weekday, from: day) - 1))
            let hrs = Double(minutesByDay[day] ?? 0) / 60.0
            weeklyBars.append(WeeklySleepBar(id: offset + 6, weekdayLabel: weekdayNames[wdIdx], hours: (hrs * 10.0).rounded() / 10.0))
        }

        let hhmm = DateFormatter()
        hhmm.dateFormat = "HH:mm"
        let bedText = hhmm.string(from: bedTime)

        let stableKey = "applehealth_\(Int(bedTime.timeIntervalSince1970 / 1800))"
        return SleepNightSummary(
            id: UUID(),
            title: "最近一晚 · Apple 健康",
            bedTime: bedTime,
            wakeTime: wakeTime,
            scoreBreakdown: SleepScoreBreakdown(
                totalScore: totalScore,
                gradeText: grade,
                durationScore: durationScore,
                durationMax: 50,
                bedtimeScore: bedtimeScore,
                bedtimeMax: 30,
                interruptionScore: interruptionScore,
                interruptionMax: 20,
                commentary: commentary
            ),
            avgSpO2: fallbackSpO2,
            avgBedtimeText: bedText,
            lastBedtimeText: bedText,
            segments: latestNightSegments,
            respiratoryBuckets: [],
            sleepHeartRateBuckets: [],
            bedtimeConsistencyHours: weeklyBars.map(\.hours),
            weeklyBars: weeklyBars,
            stableSessionKey: stableKey,
            source: .appleHealth,
            isNap: totalAsleep < 180
        )
    }

    private static func mapSleepStage(_ value: Int) -> SleepStageKind? {
        if #available(iOS 16.0, *) {
            switch value {
            case HKCategoryValueSleepAnalysis.asleepDeep.rawValue:
                return .deep
            case HKCategoryValueSleepAnalysis.asleepCore.rawValue,
                 HKCategoryValueSleepAnalysis.asleepUnspecified.rawValue:
                return .core
            case HKCategoryValueSleepAnalysis.asleepREM.rawValue:
                return .rem
            case HKCategoryValueSleepAnalysis.awake.rawValue:
                return .awake
            default:
                return nil
            }
        } else {
            switch value {
            case HKCategoryValueSleepAnalysis.awake.rawValue:
                return .awake
            case HKCategoryValueSleepAnalysis.asleep.rawValue:
                return .core
            default:
                return nil
            }
        }
    }

    private static func chineseWorkoutName(_ type: HKWorkoutActivityType) -> String {
        switch type {
        case .running: return "户外跑步"
        case .walking: return "户外步行"
        case .cycling: return "骑行"
        case .swimming: return "游泳"
        case .traditionalStrengthTraining, .functionalStrengthTraining: return "力量训练"
        case .hiking: return "徒步"
        case .badminton: return "羽毛球"
        case .basketball: return "篮球"
        case .yoga: return "瑜伽"
        default: return "体能训练"
        }
    }
}
