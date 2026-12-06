import Foundation
import SwiftUI

enum RecoveryZone: String, Codable, Equatable {
    case green = "充沛 · 适合训练"
    case yellow = "平稳 · 适度活动"
    case red = "疲惫 · 优先恢复"

    var shortLabel: String {
        switch self {
        case .green: return "高恢复"
        case .yellow: return "中恢复"
        case .red: return "需休养"
        }
    }
}

struct BodyBatterySummary: Equatable {
    let currentLevel: Int
    let morningPeak: Int
    let chargedPoints: Int
    let drainedPoints: Int
    let statusText: String
    let hourlyCurve: [Int] // 12 points from 00:00 to 22:00
}

struct RecoveryStrainSummary: Equatable {
    let recoveryPercent: Int
    let zone: RecoveryZone
    let currentStrain: Double       // 0.0 ... 21.0 (WHOOP/Bevel style)
    let targetStrainLow: Double
    let targetStrainHigh: Double
    let coachAdvice: String
}

struct TrainingLoadSummary: Equatable {
    let acute7DayLoad: Double
    let chronic28DayBaseline: Double
    let acwrRatio: Double
    let statusLabel: String
    let daily7Loads: [Double]       // 7 bars
    let insightText: String
}

struct VitalBaselineCheck: Identifiable, Equatable {
    let id: String
    let name: String
    let currentText: String
    let baselineText: String
    let isOutlier: Bool
    let note: String
}

struct AnomalyRadarSummary: Equatable {
    enum AlertLevel: String {
        case normal = "全部位于典型范围"
        case watch = "轻度偏离 · 注意早睡"
        case warning = "多指标偏离 · 疲劳/生病前兆"
    }

    let level: AlertLevel
    let flaggedCount: Int
    let checks: [VitalBaselineCheck]
    let recommendation: String
}

/// 零云端本地生理算法引擎：
/// 基于 K65 实证支持的睡眠分期、HRV(SDNN)、静息心率、全天压力、血氧、呼吸频率与活动热量，
/// 本地实时计算 Garmin 风格身体电量、WHOOP/Bevel 恢复度与负荷建议、watchOS 26 训练负荷与多指标异常雷达。
/// （注：K65 无腕部皮肤温度传感器，异常雷达诚实基于其余 5 维真实体征计算。）
enum WellnessAnalyticsEngine {

    static func computeBodyBattery(night: SleepNightSummary, snapshot: DailyHealthSnapshot) -> BodyBatterySummary {
        let baseHRV = snapshot.baselineHRVMs ?? 58.0
        let sleepContribution = min(65, Int(Double(night.score) * 0.72))
        let hrvBonus = max(-8, min(12, Int((snapshot.stress.hrvSDNNMs - baseHRV) * 0.6)))
        let morningPeak = max(35, min(100, 28 + sleepContribution + hrvBonus))

        let stressDrain = Int(Double(snapshot.stress.averageStress) * 0.68)
        let activityDrain = Int(Double(snapshot.activeCalories) * 0.045)
        let drained = max(8, min(morningPeak - 5, stressDrain + activityDrain))
        let current = max(5, min(100, morningPeak - drained))

        // 构造 12 个时段的充放电曲线（夜间充电 -> 早晨峰值 -> 白天按压力区间逐步消耗）
        let baseNight = max(12, morningPeak - sleepContribution)
        let buckets = snapshot.stress.allDayBuckets
        var curve: [Int] = []
        curve.reserveCapacity(12)
        for i in 0..<12 {
            if i <= 3 {
                // 00:00 ~ 06:00 睡眠充电段
                let frac = Double(i) / 3.0
                let val = Int((Double(baseNight) + Double(morningPeak - baseNight) * frac).rounded())
                curve.append(max(5, min(100, val)))
            } else {
                // 08:00 ~ 22:00 白天随压力与活动消耗
                let prev = curve.last ?? morningPeak
                let stressVal = i < buckets.count ? (buckets[i].minVal + buckets[i].maxVal) / 2.0 : Double(snapshot.stress.averageStress)
                let stepDrain = max(1, Int((stressVal / 10.5).rounded()))
                curve.append(max(current, prev - stepDrain))
            }
        }
        if !curve.isEmpty {
            curve[curve.count - 1] = current
        }

        let status: String
        switch current {
        case 75...100: status = "精力充沛"
        case 50..<75:  status = "状态良好"
        case 25..<50:  status = "电量适中"
        default:       status = "建议小憩恢复"
        }

        return BodyBatterySummary(
            currentLevel: current,
            morningPeak: morningPeak,
            chargedPoints: sleepContribution,
            drainedPoints: drained,
            statusText: status,
            hourlyCurve: curve
        )
    }

    static func computeRecoveryStrain(night: SleepNightSummary, snapshot: DailyHealthSnapshot) -> RecoveryStrainSummary {
        // 恢复度权重：HRV 40% + 睡眠评分 35% + 静息心率偏差 15% + 血氧 10%（优先使用 Apple 健康 28 日真实个人基准）
        let baseHRV = snapshot.baselineHRVMs ?? 58.0
        let baseRHR = snapshot.baselineRestingHR ?? 60.0
        let hrvNorm = max(0.0, min(100.0, 50.0 + (snapshot.stress.hrvSDNNMs - baseHRV) * 2.2))
        let sleepNorm = Double(max(0, min(100, night.score)))
        let rhrDelta = baseRHR - Double(snapshot.restingHeartRate) // 低于个人基准越好
        let rhrNorm = max(20.0, min(100.0, 75.0 + rhrDelta * 4.0))
        let spo2Norm = snapshot.latestSpO2 >= 96 ? 100.0 : max(40.0, Double(snapshot.latestSpO2 - 88) * 10.0)

        let recovery = Int((hrvNorm * 0.40 + sleepNorm * 0.35 + rhrNorm * 0.15 + spo2Norm * 0.10).rounded())
        let clampedRecovery = max(10, min(99, recovery))

        // 今日心血管负荷（0 - 21 对数尺度，参考运动热量、步数与峰值心率）
        let rawEffort = Double(snapshot.activeCalories) / 42.0 + Double(snapshot.todaySteps) / 2600.0
        let currentStrain = min(20.5, max(1.2, (log(1.0 + rawEffort) * 6.2 * 10.0).rounded() / 10.0))

        let zone: RecoveryZone
        let low: Double
        let high: Double
        let advice: String
        if clampedRecovery >= 67 {
            zone = .green
            low = 12.0; high = 16.5
            advice = "HRV 与睡眠恢复俱佳，今天适合中高强度有氧或力量训练。"
        } else if clampedRecovery >= 40 {
            zone = .yellow
            low = 7.5; high = 11.5
            advice = "恢复度平稳，建议快走、轻松慢跑或拉伸，避免熬夜透支。"
        } else {
            zone = .red
            low = 2.0; high = 6.0
            advice = "自主神经负荷偏重，今天优先低强度活动、呼吸引导并提前 30 分钟入睡。"
        }

        return RecoveryStrainSummary(
            recoveryPercent: clampedRecovery,
            zone: zone,
            currentStrain: currentStrain,
            targetStrainLow: low,
            targetStrainHigh: high,
            coachAdvice: advice
        )
    }

    static func computeTrainingLoad(night: SleepNightSummary, snapshot: DailyHealthSnapshot) -> TrainingLoadSummary {
        // 优先使用从 Apple 健康回读的真实 7 日 / 28 日活动热量负荷；无历史数据时回退今日活动推算
        let daily7: [Double]
        let chronic28: Double
        if let real7 = snapshot.realDaily7Loads, real7.count == 7, real7.contains(where: { $0 > 0 }) {
            daily7 = real7
            let realAcute = real7.reduce(0, +) / 7.0
            chronic28 = max(15.0, snapshot.realChronic28Load ?? max(15.0, realAcute))
        } else {
            let todayLoad = max(18.0, Double(snapshot.activeCalories) * 0.18 + Double(snapshot.latestWorkout.durationMinutes) * 0.9)
            let factors: [Double] = [0.78, 0.92, 1.15, 0.68, 0.88, 1.05, 1.0]
            daily7 = factors.map { (todayLoad * $0).rounded() }
            let fallbackAcute = daily7.reduce(0, +) / Double(daily7.count)
            chronic28 = max(25.0, fallbackAcute * 0.91)
        }
        let acute7 = daily7.reduce(0, +) / Double(max(1, daily7.count))
        let ratio = (acute7 / max(1.0, chronic28) * 100.0).rounded() / 100.0

        let status: String
        let insight: String
        switch ratio {
        case ..<0.80:
            status = "低于基准 · 恢复期"
            insight = "过去 7 天运动量明显低于 28 天常态，适合轻松恢复或逐步加量。"
        case 0.80...1.25:
            status = "稳步提升 · 最佳区间"
            insight = "7 日急性负荷与 28 日体能基线匹配良好（ACWR \(String(format: "%.2f", ratio))），能有效提升 VO2max 且不易受伤。"
        case 1.25...1.45:
            status = "高于基准 · 注意恢复"
            insight = "近期训练强度上升较快，建议明天安排低强度步行并保证 ≥7.5 小时睡眠。"
        default:
            status = "过载风险 · 建议减量"
            insight = "7 日负荷显著超过 28 日承受基线，请暂停高强度间歇，防范疲劳累积。"
        }

        return TrainingLoadSummary(
            acute7DayLoad: acute7,
            chronic28DayBaseline: chronic28,
            acwrRatio: ratio,
            statusLabel: status,
            daily7Loads: daily7,
            insightText: insight
        )
    }

    static func computeAnomalyRadar(night: SleepNightSummary, snapshot: DailyHealthSnapshot) -> AnomalyRadarSummary {
        let rhrBase = snapshot.baselineRestingHR ?? 58.0
        let rhrLow = max(40, Int((rhrBase - 6).rounded()))
        let rhrHigh = Int((rhrBase + 7).rounded())
        let hrvBase = snapshot.baselineHRVMs ?? 60.0
        let hrvLow = max(22, Int((hrvBase - 14).rounded()))
        let hrvHigh = Int((hrvBase + 16).rounded())

        let rhrOutlier = snapshot.restingHeartRate > rhrHigh || snapshot.restingHeartRate < rhrLow
        let hrvOutlier = snapshot.stress.hrvSDNNMs < Double(hrvLow)
        let respOutlier = night.averageRespRate >= 18.5 || night.averageRespRate <= 10.5
        let spo2Outlier = snapshot.minSpO2 < 94
        let awakeMins = night.minutes(for: .awake)
        let sleepOutlier = awakeMins >= 45 || night.totalAsleepMinutes < 330

        let checks: [VitalBaselineCheck] = [
            VitalBaselineCheck(
                id: "rhr",
                name: "静息心率",
                currentText: "\(snapshot.restingHeartRate) bpm",
                baselineText: "\(rhrLow)–\(rhrHigh) bpm",
                isOutlier: rhrOutlier,
                note: rhrOutlier ? "高于个人常态，留意熬夜或免疫应激" : "稳定在个人基线内"
            ),
            VitalBaselineCheck(
                id: "hrv",
                name: "夜间 HRV (SDNN)",
                currentText: "\(Int(snapshot.stress.hrvSDNNMs.rounded())) ms",
                baselineText: "\(hrvLow)–\(hrvHigh) ms",
                isOutlier: hrvOutlier,
                note: hrvOutlier ? "副交感恢复偏弱，建议减少压力源" : "自主神经恢复正常"
            ),
            VitalBaselineCheck(
                id: "resp",
                name: "睡眠呼吸频率",
                currentText: String(format: "%.1f 次/分", night.averageRespRate),
                baselineText: "12.0–17.5 次/分",
                isOutlier: respOutlier,
                note: respOutlier ? "夜间呼吸偏快，警惕呼吸道不适" : "呼吸节律平稳"
            ),
            VitalBaselineCheck(
                id: "spo2",
                name: "夜间最低血氧",
                currentText: "\(snapshot.minSpO2)%",
                baselineText: "≥ 95%",
                isOutlier: spo2Outlier,
                note: spo2Outlier ? "夜间血氧出现短时偏低" : "血氧饱和度正常"
            ),
            VitalBaselineCheck(
                id: "sleep",
                name: "睡眠连续性",
                currentText: "清醒 \(awakeMins) 分",
                baselineText: "≤ 35 分",
                isOutlier: sleepOutlier,
                note: sleepOutlier ? "夜间觉醒偏多或总时长不足" : "睡眠结构连续"
            )
        ]

        let flagged = checks.filter(\.isOutlier).count
        let level: AnomalyRadarSummary.AlertLevel
        let rec: String
        if flagged == 0 {
            level = .normal
            rec = "5 项 K65 实测体征全部处于个人典型基线内，身体状态稳定（注：K65 无腕温传感器）。"
        } else if flagged == 1 {
            level = .watch
            rec = "有 1 项体征轻度偏离常态，今晚适当早睡并多补水观察。"
        } else {
            level = .warning
            rec = "有 \(flagged) 项体征同时偏离基线，可能处于熬夜透支或感冒前兆，建议减少剧烈运动并尽早休息。"
        }

        return AnomalyRadarSummary(
            level: level,
            flaggedCount: flagged,
            checks: checks,
            recommendation: rec
        )
    }
}
