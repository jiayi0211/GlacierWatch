import Foundation
import HealthKit

final class HealthKitManager: ObservableObject {
    @Published var isAuthorized: Bool = false
    @Published var statusText: String = "待授权 Apple 健康"
    @Published var lastCommittedAt: Date?

    private let store = HKHealthStore()

    var isHealthDataAvailable: Bool {
        HKHealthStore.isHealthDataAvailable()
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

    private var readTypes: Set<HKObjectType> {
        Set(shareTypes.map { $0 as HKObjectType })
    }

    func requestAuthorization() async -> Bool {
        guard isHealthDataAvailable else {
            await MainActor.run { self.statusText = "当前设备不支持 HealthKit" }
            return false
        }
        do {
            try await store.requestAuthorization(toShare: shareTypes, read: readTypes)
            await MainActor.run {
                self.isAuthorized = true
                self.statusText = "HealthKit 已授权（11 项指标）"
            }
            return true
        } catch {
            await MainActor.run {
                self.isAuthorized = false
                self.statusText = "授权失败: \(error.localizedDescription)"
            }
            return false
        }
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

    func saveSleepNight(_ night: SleepNightSummary) async throws -> Int {
        try await ensureAuthorized()
        guard let sleepType = HKObjectType.categoryType(forIdentifier: .sleepAnalysis) else { return 0 }

        var samples: [HKCategorySample] = []
        for seg in night.segments where seg.end > seg.start {
            let syncID = "glacierwatch.sleep.\(Int(seg.start.timeIntervalSince1970)).\(seg.stage.rawValue)"
            let meta: [String: Any] = [
                HKMetadataKeyExternalUUID: syncID,
                HKMetadataKeySyncIdentifier: syncID,
                HKMetadataKeySyncVersion: 1
            ]
            samples.append(HKCategorySample(
                type: sleepType,
                value: seg.stage.hkCategoryValue,
                start: seg.start,
                end: seg.end,
                metadata: meta
            ))
        }
        try await saveObjects(samples)
        await MainActor.run {
            self.lastCommittedAt = Date()
            self.statusText = "已写入 \(samples.count) 段睡眠分期"
        }
        return samples.count
    }

    /// 呼吸引导完成后写入 Apple 健康「正念分钟」
    func saveMindfulSession(start: Date, end: Date) async throws {
        try await ensureAuthorized()
        guard end > start, let mindfulType = HKObjectType.categoryType(forIdentifier: .mindfulSession) else { return }
        let syncID = "glacierwatch.mindful.\(Int(start.timeIntervalSince1970))"
        let sample = HKCategorySample(
            type: mindfulType,
            value: HKCategoryValue.notApplicable.rawValue,
            start: start,
            end: end,
            metadata: [HKMetadataKeySyncIdentifier: syncID, HKMetadataKeySyncVersion: 1]
        )
        try await saveObjects([sample])
        await MainActor.run {
            self.lastCommittedAt = Date()
            self.statusText = "已写入正念分钟"
        }
    }

    /// 一键写入全量体能数据：睡眠四分期 + 心率 + 静息心率 + 睡眠呼吸频率 + 血氧 + HRV(SDNN) + VO2max + 步数/热量/运动
    func saveFullDailyBundle(night: SleepNightSummary, snapshot: DailyHealthSnapshot) async throws -> String {
        let sleepCount = try await saveSleepNight(night)

        var quantitySamples: [HKQuantitySample] = []
        let now = Date()
        let tenMinAgo = Calendar.current.date(byAdding: .minute, value: -10, to: now) ?? now
        let dayStart = Calendar.current.startOfDay(for: now)
        let dayKey = Int(dayStart.timeIntervalSince1970)
        let bpmUnit = HKUnit.count().unitDivided(by: .minute())

        if let hrType = HKObjectType.quantityType(forIdentifier: .heartRate) {
            let sid = "glacierwatch.hr.\(Int(now.timeIntervalSince1970 / 300))"
            quantitySamples.append(HKQuantitySample(
                type: hrType,
                quantity: HKQuantity(unit: bpmUnit, doubleValue: Double(snapshot.currentHeartRate)),
                start: tenMinAgo,
                end: now,
                metadata: [HKMetadataKeySyncIdentifier: sid, HKMetadataKeySyncVersion: 1]
            ))
        }

        if let restType = HKObjectType.quantityType(forIdentifier: .restingHeartRate) {
            let sid = "glacierwatch.resthr.\(dayKey)"
            quantitySamples.append(HKQuantitySample(
                type: restType,
                quantity: HKQuantity(unit: bpmUnit, doubleValue: Double(snapshot.restingHeartRate)),
                start: dayStart,
                end: now,
                metadata: [HKMetadataKeySyncIdentifier: sid, HKMetadataKeySyncVersion: 1]
            ))
        }

        if let respType = HKObjectType.quantityType(forIdentifier: .respiratoryRate) {
            let sid = "glacierwatch.resp.\(dayKey)"
            quantitySamples.append(HKQuantitySample(
                type: respType,
                quantity: HKQuantity(unit: bpmUnit, doubleValue: night.averageRespRate),
                start: night.bedTime,
                end: night.wakeTime,
                metadata: [HKMetadataKeySyncIdentifier: sid, HKMetadataKeySyncVersion: 1]
            ))
        }

        if let spo2Type = HKObjectType.quantityType(forIdentifier: .oxygenSaturation) {
            let fraction = min(1.0, max(0.0, Double(snapshot.latestSpO2) / 100.0))
            let sid = "glacierwatch.spo2.\(Int(now.timeIntervalSince1970 / 600))"
            quantitySamples.append(HKQuantitySample(
                type: spo2Type,
                quantity: HKQuantity(unit: .percent(), doubleValue: fraction),
                start: tenMinAgo,
                end: now,
                metadata: [HKMetadataKeySyncIdentifier: sid, HKMetadataKeySyncVersion: 1]
            ))
        }

        if let hrvType = HKObjectType.quantityType(forIdentifier: .heartRateVariabilitySDNN) {
            let sid = "glacierwatch.hrv.\(dayKey)"
            quantitySamples.append(HKQuantitySample(
                type: hrvType,
                quantity: HKQuantity(unit: HKUnit.secondUnit(with: .milli), doubleValue: snapshot.stress.hrvSDNNMs),
                start: night.bedTime,
                end: night.wakeTime,
                metadata: [HKMetadataKeySyncIdentifier: sid, HKMetadataKeySyncVersion: 1]
            ))
        }

        if let vo2Type = HKObjectType.quantityType(forIdentifier: .vo2Max) {
            let vo2Unit = HKUnit.literUnit(with: .milli)
                .unitDivided(by: HKUnit.gramUnit(with: .kilo).unitMultiplied(by: .minute()))
            let sid = "glacierwatch.vo2.\(dayKey)"
            quantitySamples.append(HKQuantitySample(
                type: vo2Type,
                quantity: HKQuantity(unit: vo2Unit, doubleValue: snapshot.vo2Max),
                start: tenMinAgo,
                end: now,
                metadata: [HKMetadataKeySyncIdentifier: sid, HKMetadataKeySyncVersion: 1]
            ))
        }

        if let stepType = HKObjectType.quantityType(forIdentifier: .stepCount) {
            let sid = "glacierwatch.steps.\(dayKey)"
            quantitySamples.append(HKQuantitySample(
                type: stepType,
                quantity: HKQuantity(unit: .count(), doubleValue: Double(snapshot.todaySteps)),
                start: dayStart,
                end: now,
                metadata: [HKMetadataKeySyncIdentifier: sid, HKMetadataKeySyncVersion: 1]
            ))
        }

        if let energyType = HKObjectType.quantityType(forIdentifier: .activeEnergyBurned) {
            let sid = "glacierwatch.kcal.\(dayKey)"
            quantitySamples.append(HKQuantitySample(
                type: energyType,
                quantity: HKQuantity(unit: .kilocalorie(), doubleValue: Double(snapshot.activeCalories)),
                start: dayStart,
                end: now,
                metadata: [HKMetadataKeySyncIdentifier: sid, HKMetadataKeySyncVersion: 1]
            ))
        }

        if !quantitySamples.isEmpty {
            try await saveObjects(quantitySamples)
        }
        try await saveWorkout(snapshot.latestWorkout)

        let summary = "已写入 \(sleepCount) 段睡眠 + 心率/呼吸/血氧/HRV/VO2max"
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
}
