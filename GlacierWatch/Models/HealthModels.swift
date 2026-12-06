import Foundation
import HealthKit

enum SleepStageKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case awake
    case rem
    case core
    case deep

    var id: String { rawValue }

    var chineseName: String {
        switch self {
        case .deep: return "深度睡眠"
        case .core: return "核心睡眠"
        case .rem: return "快速动眼睡眠"
        case .awake: return "清醒时间"
        }
    }

    var shortName: String {
        switch self {
        case .deep: return "深睡"
        case .core: return "核心"
        case .rem: return "REM"
        case .awake: return "清醒"
        }
    }

    var hkIdentifierLabel: String {
        switch self {
        case .deep: return "asleepDeep"
        case .core: return "asleepCore"
        case .rem: return "asleepREM"
        case .awake: return "awake"
        }
    }

    var hkCategoryValue: Int {
        if #available(iOS 16.0, *) {
            switch self {
            case .deep: return HKCategoryValueSleepAnalysis.asleepDeep.rawValue
            case .core: return HKCategoryValueSleepAnalysis.asleepCore.rawValue
            case .rem: return HKCategoryValueSleepAnalysis.asleepREM.rawValue
            case .awake: return HKCategoryValueSleepAnalysis.awake.rawValue
            }
        } else {
            switch self {
            case .awake: return HKCategoryValueSleepAnalysis.awake.rawValue
            case .deep, .core, .rem: return HKCategoryValueSleepAnalysis.asleep.rawValue
            }
        }
    }
}

struct SleepSegment: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let stage: SleepStageKind
    let start: Date
    let end: Date

    init(id: UUID = UUID(), stage: SleepStageKind, start: Date, end: Date) {
        self.id = id
        self.stage = stage
        self.start = start
        self.end = end
    }

    var durationMinutes: Int {
        max(1, Int(end.timeIntervalSince(start) / 60.0))
    }

    private static let timeFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm"
        return fmt
    }()

    var timeRangeText: String {
        "\(Self.timeFormatter.string(from: start))–\(Self.timeFormatter.string(from: end))"
    }
}

struct RangeBucket: Identifiable, Codable, Equatable, Sendable {
    let id: Int
    let minVal: Double
    let maxVal: Double
}

struct SleepScoreBreakdown: Codable, Equatable, Sendable {
    let totalScore: Int
    let gradeText: String
    let durationScore: Int
    let durationMax: Int
    let bedtimeScore: Int
    let bedtimeMax: Int
    let interruptionScore: Int
    let interruptionMax: Int
    let commentary: String
}

struct WeeklySleepBar: Identifiable, Codable, Equatable, Sendable {
    let id: Int
    let weekdayLabel: String
    let hours: Double
}

struct UnstagedSleepInterval: Codable, Equatable, Sendable {
    let start: Date
    let end: Date

    var durationMinutes: Int {
        max(1, Int((end.timeIntervalSince(start) / 60.0).rounded()))
    }
}

struct SleepNightSummary: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let title: String
    let bedTime: Date
    let wakeTime: Date
    let scoreBreakdown: SleepScoreBreakdown
    let avgSpO2: Int?
    let avgBedtimeText: String
    let lastBedtimeText: String
    let segments: [SleepSegment]
    let respiratoryBuckets: [RangeBucket]
    let sleepHeartRateBuckets: [RangeBucket]
    let bedtimeConsistencyHours: [Double]
    let weeklyBars: [WeeklySleepBar]
    /// 仅当原始睡眠文件只含起止时间/事件而无分期时记录未分期睡眠总时长与分段区间（绝不捏造浅睡分期）
    var unstagedAsleepMinutes: Int? = nil
    var unstagedIntervals: [UnstagedSleepInterval]? = nil

    var score: Int { scoreBreakdown.totalScore }

    func minutes(for stage: SleepStageKind) -> Int {
        segments.filter { $0.stage == stage }.reduce(0) { $0 + $1.durationMinutes }
    }

    var totalAsleepMinutes: Int {
        if segments.isEmpty, let unstaged = unstagedAsleepMinutes {
            return unstaged
        }
        return minutes(for: .deep) + minutes(for: .core) + minutes(for: .rem)
    }

    var formattedDuration: String {
        Self.formatChineseMinutes(totalAsleepMinutes)
    }

    var compactDuration: String {
        let h = totalAsleepMinutes / 60
        let m = totalAsleepMinutes % 60
        return "\(h)h \(String(format: "%02d", m))m"
    }

    var averageRespRate: Double {
        guard !respiratoryBuckets.isEmpty else { return 14.5 }
        let sum = respiratoryBuckets.reduce(0.0) { $0 + ($1.minVal + $1.maxVal) / 2.0 }
        return sum / Double(respiratoryBuckets.count)
    }

    var sleepMinHR: Int { Int(sleepHeartRateBuckets.map(\.minVal).min() ?? 56) }
    var sleepMaxHR: Int { Int(sleepHeartRateBuckets.map(\.maxVal).max() ?? 85) }
    var respMin: Int { Int(respiratoryBuckets.map(\.minVal).min() ?? 11) }
    var respMax: Int { Int(respiratoryBuckets.map(\.maxVal).max() ?? 20) }

    var weeklyAverageMinutes: Int {
        guard !weeklyBars.isEmpty else { return 409 }
        let avgHours = weeklyBars.map(\.hours).reduce(0, +) / Double(weeklyBars.count)
        return Int((avgHours * 60.0).rounded())
    }

    static func formatChineseMinutes(_ mins: Int) -> String {
        let h = mins / 60
        let m = mins % 60
        if h == 0 { return "\(m) 分钟" }
        if m == 0 { return "\(h) 小时" }
        return "\(h) 小时 \(m) 分钟"
    }

    static func formatMinutes(_ mins: Int) -> String {
        let h = mins / 60
        let m = mins % 60
        if h == 0 { return "\(m)m" }
        return "\(h)h \(String(format: "%02d", m))m"
    }

    static func sampleNights() -> [SleepNightSummary] {
        let cal = Calendar.current
        let today = cal.startOfDay(for: Date())
        func dt(_ dayOffset: Int, _ h: Int, _ m: Int) -> Date {
            let base = cal.date(byAdding: .day, value: dayOffset, to: today) ?? today
            return cal.date(bySettingHour: h, minute: m, second: 0, of: base) ?? base
        }

        let segs: [SleepSegment] = [
            SleepSegment(stage: .awake, start: dt(0, 0, 37), end: dt(0, 0, 41)),
            SleepSegment(stage: .core,  start: dt(0, 0, 41), end: dt(0, 1, 2)),
            SleepSegment(stage: .deep,  start: dt(0, 1, 2),  end: dt(0, 1, 21)),
            SleepSegment(stage: .core,  start: dt(0, 1, 21), end: dt(0, 1, 38)),
            SleepSegment(stage: .rem,   start: dt(0, 1, 38), end: dt(0, 1, 58)),
            SleepSegment(stage: .core,  start: dt(0, 1, 58), end: dt(0, 2, 16)),
            SleepSegment(stage: .awake, start: dt(0, 2, 16), end: dt(0, 2, 19)),
            SleepSegment(stage: .core,  start: dt(0, 2, 19), end: dt(0, 2, 41)),
            SleepSegment(stage: .deep,  start: dt(0, 2, 41), end: dt(0, 2, 58)),
            SleepSegment(stage: .awake, start: dt(0, 2, 58), end: dt(0, 3, 1)),
            SleepSegment(stage: .rem,   start: dt(0, 3, 1),  end: dt(0, 3, 18)),
            SleepSegment(stage: .core,  start: dt(0, 3, 18), end: dt(0, 4, 19)),
            SleepSegment(stage: .deep,  start: dt(0, 4, 19), end: dt(0, 4, 32)),
            SleepSegment(stage: .rem,   start: dt(0, 4, 32), end: dt(0, 5, 25)),
            SleepSegment(stage: .awake, start: dt(0, 5, 25), end: dt(0, 5, 27)),
            SleepSegment(stage: .core,  start: dt(0, 5, 27), end: dt(0, 6, 21)),
            SleepSegment(stage: .rem,   start: dt(0, 6, 21), end: dt(0, 6, 51)),
            SleepSegment(stage: .core,  start: dt(0, 6, 51), end: dt(0, 7, 37))
        ]

        let respData: [(Double, Double)] = [
            (14,16),(14,15),(13,16),(14,16),(13,16),(13,13),(13,15),
            (11,15),(14,15),(14,20),(13,14),(13,14),(14,17),(13,14)
        ]
        let hrData: [(Double, Double)] = [
            (68,72),(72,77),(73,85),(71,78),(63,75),(59,74),(56,62),
            (59,71),(59,66),(59,66),(59,64),(59,64),(59,69),(59,61)
        ]

        let night = SleepNightSummary(
            id: UUID(),
            title: "昨晚",
            bedTime: dt(0, 0, 37),
            wakeTime: dt(0, 7, 37),
            scoreBreakdown: SleepScoreBreakdown(
                totalScore: 90,
                gradeText: "高",
                durationScore: 42,
                durationMax: 50,
                bedtimeScore: 30,
                bedtimeMax: 30,
                interruptionScore: 18,
                interruptionMax: 20,
                commentary: "昨晚按时就寝提升了你的得分。你赢得了 90 分。非常棒。"
            ),
            avgSpO2: 98,
            avgBedtimeText: "00:41",
            lastBedtimeText: "00:37",
            segments: segs,
            respiratoryBuckets: respData.enumerated().map { RangeBucket(id: $0.offset, minVal: $0.element.0, maxVal: $0.element.1) },
            sleepHeartRateBuckets: hrData.enumerated().map { RangeBucket(id: $0.offset, minVal: $0.element.0, maxVal: $0.element.1) },
            bedtimeConsistencyHours: [6.8, 5.4, 0, 6.4, 7.1, 6.9, 5.5, 6.5, 6.2, 4.9, 5.6, 8.1, 6.6],
            weeklyBars: [
                WeeklySleepBar(id: 0, weekdayLabel: "五", hours: 6.4),
                WeeklySleepBar(id: 1, weekdayLabel: "六", hours: 6.6),
                WeeklySleepBar(id: 2, weekdayLabel: "日", hours: 8.4),
                WeeklySleepBar(id: 3, weekdayLabel: "一", hours: 6.2),
                WeeklySleepBar(id: 4, weekdayLabel: "二", hours: 6.5),
                WeeklySleepBar(id: 5, weekdayLabel: "三", hours: 7.1),
                WeeklySleepBar(id: 6, weekdayLabel: "四", hours: 6.6)
            ]
        )
        return [night]
    }
}

struct StressHRVSummary: Codable, Equatable {
    var averageStress: Int
    var gradeText: String
    var relaxPercent: Int
    var normalPercent: Int
    var highPercent: Int
    var commentary: String
    var allDayBuckets: [RangeBucket]
    var hrvSDNNMs: Double
    var hrvBaselineDeltaPercent: Int
    var hrvTrendPoints: [Double]

    var minStress: Int { Int(allDayBuckets.map(\.minVal).min() ?? 18) }
    var maxStress: Int { Int(allDayBuckets.map(\.maxVal).max() ?? 62) }

    static let sample = StressHRVSummary(
        averageStress: 32,
        gradeText: "轻松",
        relaxPercent: 64,
        normalPercent: 28,
        highPercent: 8,
        commentary: "今日自主神经负荷处于轻松区间，仅在午后短时冲高至 62，晚间恢复平稳。",
        allDayBuckets: [
            (18,24),(20,26),(22,30),(28,44),(36,52),(42,62),
            (38,54),(30,44),(26,38),(24,34),(22,30),(20,27)
        ].enumerated().map { RangeBucket(id: $0.offset, minVal: Double($0.element.0), maxVal: Double($0.element.1)) },
        hrvSDNNMs: 64.0,
        hrvBaselineDeltaPercent: 6,
        hrvTrendPoints: [56, 59, 54, 61, 63, 64]
    )
}

struct WorkoutSummary: Identifiable, Codable, Equatable {
    let id: UUID
    let title: String
    let start: Date
    let end: Date
    let distanceMeters: Double
    let activeCalories: Double

    init(
        id: UUID = UUID(),
        title: String,
        start: Date,
        end: Date,
        distanceMeters: Double,
        activeCalories: Double
    ) {
        self.id = id
        self.title = title
        self.start = start
        self.end = end
        self.distanceMeters = distanceMeters
        self.activeCalories = activeCalories
    }

    var durationMinutes: Int { max(1, Int(end.timeIntervalSince(start) / 60.0)) }
    var distanceKmText: String { String(format: "%.1f", distanceMeters / 1000.0) }
}

struct DailyHealthSnapshot: Codable, Equatable {
    var batteryPercent: Int
    var estimatedDaysRemaining: Int
    var currentHeartRate: Int
    var restingHeartRate: Int
    var heartRateHistory: [Int]
    var latestSpO2: Int
    var minSpO2: Int
    var maxSpO2: Int
    var spo2History: [Int]
    var vo2Max: Double
    var maximalMET: Double
    var standHours: Int
    var standGoal: Int
    var todaySteps: Int
    var stepGoal: Int
    var activeCalories: Int
    var distanceKm: Double
    var stress: StressHRVSummary
    var latestWorkout: WorkoutSummary

    // 来自 Apple 健康真实历史回读的 7日/28日负荷与个人常态基准（有值时优先驱动算法）
    var realDaily7Loads: [Double]? = nil
    var realChronic28Load: Double? = nil
    var baselineRestingHR: Double? = nil
    var baselineHRVMs: Double? = nil
    var hasRealBatteryTelemetry: Bool = false
    /// 仅当原始睡眠文件实测包含 Type 1 RR 间期时为 true（表示来源真实，不等同于 HealthKit 写入资格）
    var hasRealWatchHRV: Bool = false
    /// 仅当引擎判定满足完整未截断文件 + 时间轴可信合格 RR 测量窗口（>=60 搏 / >=120s / 伪影率 <=25% / SDNN 5..300ms）时为 true
    var isHRVHealthKitEligible: Bool = false
    /// 专供 Apple Health 写入的单窗口同源 SDNN（直接取自该合格窗口，绝不与多窗口中位数混用）
    var hrvHealthKitSDNNMs: Double? = nil
    /// 应用内专用的夜间 RMSSD（脉搏间期估计，绝不写入 HealthKit SDNN 字段）
    var watchHRVRMSSDMs: Double? = nil
    /// 合格 HRV 测量窗口真实起止时间与来源 FileID（与 `hrvHealthKitSDNNMs` 严格同源）
    var hrvMeasurementStart: Date? = nil
    var hrvMeasurementEnd: Date? = nil
    var hrvSourceFileIDHex: String? = nil

    enum CodingKeys: String, CodingKey {
        case batteryPercent, estimatedDaysRemaining, currentHeartRate, restingHeartRate
        case heartRateHistory, latestSpO2, minSpO2, maxSpO2, spo2History
        case vo2Max, maximalMET, standHours, standGoal, todaySteps, stepGoal
        case activeCalories, distanceKm, stress, latestWorkout
        case realDaily7Loads, realChronic28Load, baselineRestingHR, baselineHRVMs
        case hasRealBatteryTelemetry, hasRealWatchHRV, isHRVHealthKitEligible, hrvHealthKitSDNNMs
        case watchHRVRMSSDMs, hrvMeasurementStart, hrvMeasurementEnd, hrvSourceFileIDHex
    }

    init(
        batteryPercent: Int,
        estimatedDaysRemaining: Int,
        currentHeartRate: Int,
        restingHeartRate: Int,
        heartRateHistory: [Int],
        latestSpO2: Int,
        minSpO2: Int,
        maxSpO2: Int,
        spo2History: [Int],
        vo2Max: Double,
        maximalMET: Double,
        standHours: Int,
        standGoal: Int,
        todaySteps: Int,
        stepGoal: Int,
        activeCalories: Int,
        distanceKm: Double,
        stress: StressHRVSummary,
        latestWorkout: WorkoutSummary,
        realDaily7Loads: [Double]? = nil,
        realChronic28Load: Double? = nil,
        baselineRestingHR: Double? = nil,
        baselineHRVMs: Double? = nil,
        hasRealBatteryTelemetry: Bool = false,
        hasRealWatchHRV: Bool = false,
        isHRVHealthKitEligible: Bool = false,
        hrvHealthKitSDNNMs: Double? = nil,
        watchHRVRMSSDMs: Double? = nil,
        hrvMeasurementStart: Date? = nil,
        hrvMeasurementEnd: Date? = nil,
        hrvSourceFileIDHex: String? = nil
    ) {
        self.batteryPercent = batteryPercent
        self.estimatedDaysRemaining = estimatedDaysRemaining
        self.currentHeartRate = currentHeartRate
        self.restingHeartRate = restingHeartRate
        self.heartRateHistory = heartRateHistory
        self.latestSpO2 = latestSpO2
        self.minSpO2 = minSpO2
        self.maxSpO2 = maxSpO2
        self.spo2History = spo2History
        self.vo2Max = vo2Max
        self.maximalMET = maximalMET
        self.standHours = standHours
        self.standGoal = standGoal
        self.todaySteps = todaySteps
        self.stepGoal = stepGoal
        self.activeCalories = activeCalories
        self.distanceKm = distanceKm
        self.stress = stress
        self.latestWorkout = latestWorkout
        self.realDaily7Loads = realDaily7Loads
        self.realChronic28Load = realChronic28Load
        self.baselineRestingHR = baselineRestingHR
        self.baselineHRVMs = baselineHRVMs
        self.hasRealBatteryTelemetry = hasRealBatteryTelemetry
        self.hasRealWatchHRV = hasRealWatchHRV
        self.isHRVHealthKitEligible = isHRVHealthKitEligible
        self.hrvHealthKitSDNNMs = hrvHealthKitSDNNMs
        self.watchHRVRMSSDMs = watchHRVRMSSDMs
        self.hrvMeasurementStart = hrvMeasurementStart
        self.hrvMeasurementEnd = hrvMeasurementEnd
        self.hrvSourceFileIDHex = hrvSourceFileIDHex
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        batteryPercent = try c.decode(Int.self, forKey: .batteryPercent)
        estimatedDaysRemaining = try c.decode(Int.self, forKey: .estimatedDaysRemaining)
        currentHeartRate = try c.decode(Int.self, forKey: .currentHeartRate)
        restingHeartRate = try c.decode(Int.self, forKey: .restingHeartRate)
        heartRateHistory = try c.decode([Int].self, forKey: .heartRateHistory)
        latestSpO2 = try c.decode(Int.self, forKey: .latestSpO2)
        minSpO2 = try c.decode(Int.self, forKey: .minSpO2)
        maxSpO2 = try c.decode(Int.self, forKey: .maxSpO2)
        spo2History = try c.decode([Int].self, forKey: .spo2History)
        vo2Max = try c.decode(Double.self, forKey: .vo2Max)
        maximalMET = try c.decode(Double.self, forKey: .maximalMET)
        standHours = try c.decode(Int.self, forKey: .standHours)
        standGoal = try c.decode(Int.self, forKey: .standGoal)
        todaySteps = try c.decode(Int.self, forKey: .todaySteps)
        stepGoal = try c.decode(Int.self, forKey: .stepGoal)
        activeCalories = try c.decode(Int.self, forKey: .activeCalories)
        distanceKm = try c.decode(Double.self, forKey: .distanceKm)
        stress = try c.decode(StressHRVSummary.self, forKey: .stress)
        latestWorkout = try c.decode(WorkoutSummary.self, forKey: .latestWorkout)
        realDaily7Loads = try c.decodeIfPresent([Double].self, forKey: .realDaily7Loads)
        realChronic28Load = try c.decodeIfPresent(Double.self, forKey: .realChronic28Load)
        baselineRestingHR = try c.decodeIfPresent(Double.self, forKey: .baselineRestingHR)
        baselineHRVMs = try c.decodeIfPresent(Double.self, forKey: .baselineHRVMs)
        hasRealBatteryTelemetry = try c.decodeIfPresent(Bool.self, forKey: .hasRealBatteryTelemetry) ?? false
        hasRealWatchHRV = try c.decodeIfPresent(Bool.self, forKey: .hasRealWatchHRV) ?? false
        isHRVHealthKitEligible = try c.decodeIfPresent(Bool.self, forKey: .isHRVHealthKitEligible) ?? false
        hrvHealthKitSDNNMs = try c.decodeIfPresent(Double.self, forKey: .hrvHealthKitSDNNMs)
        watchHRVRMSSDMs = try c.decodeIfPresent(Double.self, forKey: .watchHRVRMSSDMs)
        hrvMeasurementStart = try c.decodeIfPresent(Date.self, forKey: .hrvMeasurementStart)
        hrvMeasurementEnd = try c.decodeIfPresent(Date.self, forKey: .hrvMeasurementEnd)
        hrvSourceFileIDHex = try c.decodeIfPresent(String.self, forKey: .hrvSourceFileIDHex)
    }

    var stepProgress: Double { min(1.0, Double(todaySteps) / Double(max(1, stepGoal))) }

    var shortStepsText: String {
        todaySteps >= 1000 ? String(format: "%.1f", Double(todaySteps) / 1000.0) : "\(todaySteps)"
    }

    static let sample = DailyHealthSnapshot(
        batteryPercent: 86,
        estimatedDaysRemaining: 9,
        currentHeartRate: 72,
        restingHeartRate: 58,
        heartRateHistory: [62, 66, 59, 74, 71, 96, 84, 70, 75, 72],
        latestSpO2: 98,
        minSpO2: 96,
        maxSpO2: 99,
        spo2History: [98, 99, 97, 98, 97, 99, 98, 98],
        vo2Max: 46.8,
        maximalMET: 13.4,
        standHours: 9,
        standGoal: 12,
        todaySteps: 7428,
        stepGoal: 8000,
        activeCalories: 312,
        distanceKm: 5.2,
        stress: .sample,
        latestWorkout: WorkoutSummary(
            title: "户外步行",
            start: Date().addingTimeInterval(-3600 * 3),
            end: Date().addingTimeInterval(-3600 * 3 + 38 * 60),
            distanceMeters: 3400,
            activeCalories: 168
        )
    )
}
