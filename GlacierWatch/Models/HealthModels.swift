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
    /// 是否具备夜间中断证据（nil 视为旧版持久化数据 = 有）；无证据时 UI 显示 "--"，总分按 80 分等比折算
    var interruptionAvailable: Bool? = nil
    /// 夜间中断是否来自 GlacierWatch 估算分期
    var interruptionIsEstimated: Bool? = nil

    var hasInterruptionEvidence: Bool { interruptionAvailable ?? true }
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

enum SleepSessionSource: String, Codable, Equatable, Sendable {
    case watchOriginal
    case watchRefined
    case appleHealth
    case demoPreview

    var badgeLabel: String {
        switch self {
        case .watchOriginal: return "手表原厂"
        case .watchRefined: return "手表+精算"
        case .appleHealth: return "Apple 健康"
        case .demoPreview: return "演示样例"
        }
    }
}

struct SleepOriginalStats: Codable, Equatable, Sendable {
    let bedTime: Date
    let wakeTime: Date
    let totalAsleepMinutes: Int?
    let deepMinutes: Int?
    let coreMinutes: Int?
    let remMinutes: Int?
    let awakeMinutes: Int?
    let sourceLabel: String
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
    /// 稳定会话标识（同一晚修订更新同条，不同夜晚追加保留历史）
    var stableSessionKey: String = ""
    /// 数据来源（区分手表原厂、手表精算与 Apple 健康，绝不互相无条件覆盖）
    var source: SleepSessionSource = .watchOriginal
    /// 是否为白天零星小睡/午睡（午睡绝不顶掉昨晚主睡眠）
    var isNap: Bool = false
    /// 是否仅包含就寝/起床窗口而缺少原厂已睡时长（此时不能把整段就寝窗口宣称为已睡）
    var isBedWindowOnly: Bool = false
    /// 手表原厂上报原始统计（供与实验性边界调整对照）
    var originalStats: SleepOriginalStats? = nil
    /// 实验性边界裁剪后的可选分段（默认不替换原厂展示，由用户按需切换对照）
    var experimentalAdjustedSegments: [SleepSegment]? = nil
    var experimentalAdjustmentNote: String? = nil
    var sourceFileIDHex: String? = nil
    /// GlacierWatch 手机端估算分期（仅在无原厂分期时存在；非原厂、绝不写入 Apple 健康）
    var estimatedSegments: [SleepSegment]? = nil
    var estimatedStagesNote: String? = nil

    var score: Int { scoreBreakdown.totalScore }

    func minutes(for stage: SleepStageKind) -> Int {
        segments.filter { $0.stage == stage }.reduce(0) { $0 + $1.durationMinutes }
    }

    var totalAsleepMinutes: Int {
        if !segments.isEmpty {
            return minutes(for: .deep) + minutes(for: .core) + minutes(for: .rem)
        }
        if let factoryMins = originalStats?.totalAsleepMinutes, factoryMins > 0 {
            return factoryMins
        }
        if let unstaged = unstagedAsleepMinutes, unstaged > 0 {
            return unstaged
        }
        return 0
    }

    var bedSpanMinutes: Int {
        max(0, Int((wakeTime.timeIntervalSince(bedTime) / 60.0).rounded()))
    }

    var hasSleepEvidence: Bool {
        !isBedWindowOnly && totalAsleepMinutes > 0
    }

    var formattedDuration: String {
        if totalAsleepMinutes > 0 {
            return Self.formatChineseMinutes(totalAsleepMinutes)
        }
        if isBedWindowOnly && bedSpanMinutes > 0 {
            return "就寝 \(Self.formatChineseMinutes(bedSpanMinutes))"
        }
        return "--"
    }

    var compactDuration: String {
        if totalAsleepMinutes > 0 {
            let h = totalAsleepMinutes / 60
            let m = totalAsleepMinutes % 60
            return "\(h)h \(String(format: "%02d", m))m"
        }
        if isBedWindowOnly && bedSpanMinutes > 0 {
            let h = bedSpanMinutes / 60
            let m = bedSpanMinutes % 60
            return "窗口 \(h)h\(String(format: "%02d", m))m"
        }
        return "--"
    }

    var hasHeartRateData: Bool { !sleepHeartRateBuckets.isEmpty }
    var hasRespiratoryData: Bool { !respiratoryBuckets.isEmpty }

    var averageRespRateOptional: Double? {
        guard !respiratoryBuckets.isEmpty else { return nil }
        let sum = respiratoryBuckets.reduce(0.0) { $0 + ($1.minVal + $1.maxVal) / 2.0 }
        return sum / Double(respiratoryBuckets.count)
    }

    var averageRespRate: Double {
        averageRespRateOptional ?? 0
    }

    var sleepMinHR: Int? { sleepHeartRateBuckets.map(\.minVal).min().map { Int($0.rounded()) } }
    var sleepMaxHR: Int? { sleepHeartRateBuckets.map(\.maxVal).max().map { Int($0.rounded()) } }
    var respMin: Int? { respiratoryBuckets.map(\.minVal).min().map { Int($0.rounded()) } }
    var respMax: Int? { respiratoryBuckets.map(\.maxVal).max().map { Int($0.rounded()) } }

    var axisStartText: String {
        Self.shortHMFormatter.string(from: bedTime)
    }

    var axisEndText: String {
        Self.shortHMFormatter.string(from: wakeTime)
    }

    private static let shortHMFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    var weeklyAverageMinutes: Int {
        guard !weeklyBars.isEmpty else { return totalAsleepMinutes }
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

    var minStress: Int { Int(allDayBuckets.map(\.minVal).min() ?? 0) }
    var maxStress: Int { Int(allDayBuckets.map(\.maxVal).max() ?? 0) }

    static let empty = StressHRVSummary(
        averageStress: 0,
        gradeText: "--",
        relaxPercent: 0,
        normalPercent: 0,
        highPercent: 0,
        commentary: "等待同步手表全天压力与夜间 RR 间期数据。",
        allDayBuckets: [],
        hrvSDNNMs: 0,
        hrvBaselineDeltaPercent: 0,
        hrvTrendPoints: []
    )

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

struct TimedHeartRatePoint: Codable, Equatable, Sendable {
    let timestamp: Date
    let bpm: Int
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
    /// 按设备自然日归属（`yyyy-MM-dd`），跨午夜自动滚动清零每日累计值
    var dayKey: String = DailyHealthSnapshot.makeDayKey(Date())
    /// 各项指标独立手表来源/有效性标记与测量时间戳（区分手表真机与 Apple 健康补缺，并忠实保留真实零值）
    var hasRealSteps: Bool = false
    var hasRealDistance: Bool = false
    var hasWatchCalories: Bool = false
    var hasWatchStandHours: Bool = false
    var hasWatchRestingHR: Bool = false
    var hasWatchVO2Max: Bool = false
    var hasRealHeartRate: Bool = false
    var hasRealSpO2: Bool = false
    var hasRealStress: Bool = false
    var hasRealWorkout: Bool = false
    var hasAnyHealthKitMetric: Bool = false
    var stepsMeasuredAt: Date? = nil
    var distanceMeasuredAt: Date? = nil
    var caloriesMeasuredAt: Date? = nil
    var standHoursMeasuredAt: Date? = nil
    var currentHeartRateMeasuredAt: Date? = nil
    var latestSpO2MeasuredAt: Date? = nil
    var lastWatchMetricSyncAt: Date? = nil
    var timedHeartRateHistory: [TimedHeartRatePoint] = []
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
        case hasRealBatteryTelemetry, dayKey, hasRealSteps, hasRealDistance
        case hasWatchCalories, hasWatchStandHours, hasWatchRestingHR, hasWatchVO2Max
        case hasRealHeartRate, hasRealSpO2, hasRealStress, hasRealWorkout, hasAnyHealthKitMetric
        case stepsMeasuredAt, distanceMeasuredAt, caloriesMeasuredAt, standHoursMeasuredAt
        case currentHeartRateMeasuredAt, latestSpO2MeasuredAt, lastWatchMetricSyncAt, timedHeartRateHistory
        case hasRealWatchHRV, isHRVHealthKitEligible, hrvHealthKitSDNNMs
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
        dayKey: String = DailyHealthSnapshot.makeDayKey(Date()),
        hasRealSteps: Bool = false,
        hasRealDistance: Bool = false,
        hasWatchCalories: Bool = false,
        hasWatchStandHours: Bool = false,
        hasWatchRestingHR: Bool = false,
        hasWatchVO2Max: Bool = false,
        hasRealHeartRate: Bool = false,
        hasRealSpO2: Bool = false,
        hasRealStress: Bool = false,
        hasRealWorkout: Bool = false,
        hasAnyHealthKitMetric: Bool = false,
        stepsMeasuredAt: Date? = nil,
        distanceMeasuredAt: Date? = nil,
        caloriesMeasuredAt: Date? = nil,
        standHoursMeasuredAt: Date? = nil,
        currentHeartRateMeasuredAt: Date? = nil,
        latestSpO2MeasuredAt: Date? = nil,
        lastWatchMetricSyncAt: Date? = nil,
        timedHeartRateHistory: [TimedHeartRatePoint] = [],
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
        self.dayKey = dayKey
        self.hasRealSteps = hasRealSteps
        self.hasRealDistance = hasRealDistance
        self.hasWatchCalories = hasWatchCalories
        self.hasWatchStandHours = hasWatchStandHours
        self.hasWatchRestingHR = hasWatchRestingHR
        self.hasWatchVO2Max = hasWatchVO2Max
        self.hasRealHeartRate = hasRealHeartRate
        self.hasRealSpO2 = hasRealSpO2
        self.hasRealStress = hasRealStress
        self.hasRealWorkout = hasRealWorkout
        self.hasAnyHealthKitMetric = hasAnyHealthKitMetric
        self.stepsMeasuredAt = stepsMeasuredAt
        self.distanceMeasuredAt = distanceMeasuredAt
        self.caloriesMeasuredAt = caloriesMeasuredAt
        self.standHoursMeasuredAt = standHoursMeasuredAt
        self.currentHeartRateMeasuredAt = currentHeartRateMeasuredAt
        self.latestSpO2MeasuredAt = latestSpO2MeasuredAt
        self.lastWatchMetricSyncAt = lastWatchMetricSyncAt
        self.timedHeartRateHistory = timedHeartRateHistory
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
        dayKey = try c.decodeIfPresent(String.self, forKey: .dayKey) ?? DailyHealthSnapshot.makeDayKey(Date())
        hasRealSteps = try c.decodeIfPresent(Bool.self, forKey: .hasRealSteps) ?? false
        hasRealDistance = try c.decodeIfPresent(Bool.self, forKey: .hasRealDistance) ?? false
        hasWatchCalories = try c.decodeIfPresent(Bool.self, forKey: .hasWatchCalories) ?? false
        hasWatchStandHours = try c.decodeIfPresent(Bool.self, forKey: .hasWatchStandHours) ?? false
        hasWatchRestingHR = try c.decodeIfPresent(Bool.self, forKey: .hasWatchRestingHR) ?? false
        hasWatchVO2Max = try c.decodeIfPresent(Bool.self, forKey: .hasWatchVO2Max) ?? false
        hasRealHeartRate = try c.decodeIfPresent(Bool.self, forKey: .hasRealHeartRate) ?? false
        hasRealSpO2 = try c.decodeIfPresent(Bool.self, forKey: .hasRealSpO2) ?? false
        hasRealStress = try c.decodeIfPresent(Bool.self, forKey: .hasRealStress) ?? false
        hasRealWorkout = try c.decodeIfPresent(Bool.self, forKey: .hasRealWorkout) ?? false
        hasAnyHealthKitMetric = try c.decodeIfPresent(Bool.self, forKey: .hasAnyHealthKitMetric) ?? false
        stepsMeasuredAt = try c.decodeIfPresent(Date.self, forKey: .stepsMeasuredAt)
        distanceMeasuredAt = try c.decodeIfPresent(Date.self, forKey: .distanceMeasuredAt)
        caloriesMeasuredAt = try c.decodeIfPresent(Date.self, forKey: .caloriesMeasuredAt)
        standHoursMeasuredAt = try c.decodeIfPresent(Date.self, forKey: .standHoursMeasuredAt)
        currentHeartRateMeasuredAt = try c.decodeIfPresent(Date.self, forKey: .currentHeartRateMeasuredAt)
        latestSpO2MeasuredAt = try c.decodeIfPresent(Date.self, forKey: .latestSpO2MeasuredAt)
        lastWatchMetricSyncAt = try c.decodeIfPresent(Date.self, forKey: .lastWatchMetricSyncAt)
        timedHeartRateHistory = try c.decodeIfPresent([TimedHeartRatePoint].self, forKey: .timedHeartRateHistory) ?? []
        hasRealWatchHRV = try c.decodeIfPresent(Bool.self, forKey: .hasRealWatchHRV) ?? false
        isHRVHealthKitEligible = try c.decodeIfPresent(Bool.self, forKey: .isHRVHealthKitEligible) ?? false
        hrvHealthKitSDNNMs = try c.decodeIfPresent(Double.self, forKey: .hrvHealthKitSDNNMs)
        watchHRVRMSSDMs = try c.decodeIfPresent(Double.self, forKey: .watchHRVRMSSDMs)
        hrvMeasurementStart = try c.decodeIfPresent(Date.self, forKey: .hrvMeasurementStart)
        hrvMeasurementEnd = try c.decodeIfPresent(Date.self, forKey: .hrvMeasurementEnd)
        hrvSourceFileIDHex = try c.decodeIfPresent(String.self, forKey: .hrvSourceFileIDHex)
    }

    private static let dayKeyFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    static func makeDayKey(_ date: Date) -> String {
        dayKeyFormatter.string(from: date)
    }

    static func dateRange(forDayKey key: String) -> (start: Date, end: Date)? {
        guard let start = dayKeyFormatter.date(from: key) else { return nil }
        let cal = Calendar.current
        let nextDay = cal.date(byAdding: .day, value: 1, to: start) ?? start.addingTimeInterval(86400)
        return (start, nextDay.addingTimeInterval(-1))
    }

    /// 跨午夜切换自然日时清零当日累计值（保留电量与 28 日基线）
    mutating func rollOverDayIfNeeded(now: Date = Date()) -> Bool {
        let currentKey = Self.makeDayKey(now)
        guard dayKey != currentKey else { return false }
        dayKey = currentKey
        todaySteps = 0
        activeCalories = 0
        distanceKm = 0
        standHours = 0
        hasRealSteps = false
        hasRealDistance = false
        hasWatchCalories = false
        hasWatchStandHours = false
        stepsMeasuredAt = nil
        distanceMeasuredAt = nil
        caloriesMeasuredAt = nil
        standHoursMeasuredAt = nil
        heartRateHistory = []
        timedHeartRateHistory = []
        spo2History = []
        stress.averageStress = 0
        stress.gradeText = "--"
        stress.allDayBuckets = []
        hasRealStress = false
        return true
    }

    /// 严格仅判断来自手表的真实健康指标（绝不把 Apple 健康补缺误判成手表缓存，且忠实识别 0 步/0 卡/0 站立）
    var hasAnyRealWatchMetric: Bool {
        hasRealSteps || hasRealDistance || hasWatchCalories || hasWatchStandHours
            || hasRealHeartRate || hasWatchRestingHR || hasRealSpO2 || hasRealStress || hasRealWatchHRV
    }

    var hasAnyRealHealthMetric: Bool {
        hasAnyRealWatchMetric || hasAnyHealthKitMetric || restingHeartRate > 0 || activeCalories > 0
    }

    var stepProgress: Double { min(1.0, Double(todaySteps) / Double(max(1, stepGoal))) }

    var shortStepsText: String {
        guard hasRealSteps || todaySteps > 0 else { return "--" }
        return todaySteps >= 1000 ? String(format: "%.1f", Double(todaySteps) / 1000.0) : "\(todaySteps)"
    }

    /// 生产默认空态（绝不用 7428 步 / 98% 血氧 / 72 心率假数据污染真机同步）
    static func empty(now: Date = Date()) -> DailyHealthSnapshot {
        DailyHealthSnapshot(
            batteryPercent: 0,
            estimatedDaysRemaining: 0,
            currentHeartRate: 0,
            restingHeartRate: 0,
            heartRateHistory: [],
            latestSpO2: 0,
            minSpO2: 0,
            maxSpO2: 0,
            spo2History: [],
            vo2Max: 0,
            maximalMET: 0,
            standHours: 0,
            standGoal: 12,
            todaySteps: 0,
            stepGoal: 8000,
            activeCalories: 0,
            distanceKm: 0,
            stress: .empty,
            latestWorkout: WorkoutSummary(
                title: "暂无运动记录",
                start: now,
                end: now,
                distanceMeters: 0,
                activeCalories: 0
            ),
            dayKey: makeDayKey(now)
        )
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
