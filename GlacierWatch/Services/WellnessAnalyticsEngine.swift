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

    static func computeBodyBattery(night: SleepNightSummary?, snapshot: DailyHealthSnapshot) -> BodyBatterySummary {
        // 仅存在真实已睡证据的记录才参与睡眠充电计算；仅就寝窗口记录绝不计入睡眠恢复！
        let validNight: SleepNightSummary? = (night?.hasSleepEvidence == true) ? night : nil
        guard validNight != nil || snapshot.hasAnyRealHealthMetric else {
            return BodyBatterySummary(
                currentLevel: 0,
                morningPeak: 0,
                chargedPoints: 0,
                drainedPoints: 0,
                statusText: "等待同步数据",
                hourlyCurve: Array(repeating: 0, count: 12)
            )
        }
        let baseHRV = snapshot.baselineHRVMs ?? 58.0
        let sleepScore = validNight?.score ?? 55
        let sleepContribution = validNight != nil ? min(65, Int(Double(sleepScore) * 0.72)) : 0
        let hrvBonus = snapshot.stress.hrvSDNNMs > 0 ? max(-8, min(12, Int((snapshot.stress.hrvSDNNMs - baseHRV) * 0.6))) : 0
        let morningPeak = max(35, min(100, 28 + sleepContribution + hrvBonus))

        let stressDrain = snapshot.stress.averageStress > 0 ? Int(Double(snapshot.stress.averageStress) * 0.68) : 0
        let activityDrain = Int(Double(snapshot.activeCalories) * 0.045)
        let drained = max(0, min(morningPeak - 5, stressDrain + activityDrain))
        let current = max(5, min(100, morningPeak - drained))

        let baseNight = max(12, morningPeak - sleepContribution)
        let buckets = snapshot.stress.allDayBuckets
        var curve: [Int] = []
        curve.reserveCapacity(12)
        for i in 0..<12 {
            if i <= 3 {
                let frac = Double(i) / 3.0
                let val = Int((Double(baseNight) + Double(morningPeak - baseNight) * frac).rounded())
                curve.append(max(5, min(100, val)))
            } else {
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
        if validNight == nil {
            status = "缺睡眠 · 仅活动估算"
        } else {
            switch current {
            case 75...100: status = "精力充沛"
            case 50..<75:  status = "状态良好"
            case 25..<50:  status = "电量适中"
            default:       status = "建议小憩恢复"
            }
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

    static func computeRecoveryStrain(night: SleepNightSummary?, snapshot: DailyHealthSnapshot) -> RecoveryStrainSummary {
        let validNight: SleepNightSummary? = (night?.hasSleepEvidence == true) ? night : nil
        let rawEffort = Double(snapshot.activeCalories) / 42.0 + Double(snapshot.todaySteps) / 2600.0
        let currentStrain = (snapshot.activeCalories > 0 || snapshot.todaySteps > 0)
            ? min(20.5, max(0.5, (log(1.0 + rawEffort) * 6.2 * 10.0).rounded() / 10.0))
            : 0.0

        guard validNight != nil || snapshot.stress.hrvSDNNMs > 0 || snapshot.restingHeartRate > 0 else {
            return RecoveryStrainSummary(
                recoveryPercent: 0,
                zone: .yellow,
                currentStrain: currentStrain,
                targetStrainLow: 0,
                targetStrainHigh: 0,
                coachAdvice: "尚未同步到手表有效睡眠、静息心率或夜间 RR 间期，暂不估算恢复度。"
            )
        }

        let baseHRV = snapshot.baselineHRVMs ?? 58.0
        let baseRHR = snapshot.baselineRestingHR ?? 60.0
        var weightedSum = 0.0
        var totalWeight = 0.0

        if snapshot.stress.hrvSDNNMs > 0 {
            let hrvNorm = max(0.0, min(100.0, 50.0 + (snapshot.stress.hrvSDNNMs - baseHRV) * 2.2))
            weightedSum += hrvNorm * 0.40
            totalWeight += 0.40
        }
        if let validNight {
            let sleepNorm = Double(max(0, min(100, validNight.score)))
            weightedSum += sleepNorm * 0.35
            totalWeight += 0.35
        }
        if snapshot.restingHeartRate > 0 {
            let rhrDelta = baseRHR - Double(snapshot.restingHeartRate)
            let rhrNorm = max(20.0, min(100.0, 75.0 + rhrDelta * 4.0))
            weightedSum += rhrNorm * 0.15
            totalWeight += 0.15
        }
        if snapshot.latestSpO2 >= 50 {
            let spo2Norm = snapshot.latestSpO2 >= 96 ? 100.0 : max(40.0, Double(snapshot.latestSpO2 - 88) * 10.0)
            weightedSum += spo2Norm * 0.10
            totalWeight += 0.10
        }

        let recovery = totalWeight > 0 ? Int((weightedSum / totalWeight).rounded()) : 0
        let clampedRecovery = max(10, min(99, recovery))

        let zone: RecoveryZone
        let low: Double
        let high: Double
        let advice: String
        if clampedRecovery >= 67 {
            zone = .green
            low = 12.0; high = 16.5
            advice = "现有实测体征恢复良好，今天适合中高强度有氧或力量训练。"
        } else if clampedRecovery >= 40 {
            zone = .yellow
            low = 7.5; high = 11.5
            advice = "恢复度平稳，建议快走、轻松慢跑或拉伸，避免熬夜透支。"
        } else {
            zone = .red
            low = 2.0; high = 6.0
            advice = "恢复偏低，今天优先低强度活动、呼吸引导并提前入睡。"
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

    static func computeTrainingLoad(night: SleepNightSummary?, snapshot: DailyHealthSnapshot) -> TrainingLoadSummary {
        _ = night
        if let real7 = snapshot.realDaily7Loads, real7.count == 7, real7.contains(where: { $0 > 0 }) {
            let acute7 = real7.reduce(0, +) / 7.0
            let chronic28 = max(15.0, snapshot.realChronic28Load ?? max(15.0, acute7))
            let ratio = (acute7 / max(1.0, chronic28) * 100.0).rounded() / 100.0
            let (status, insight) = describeACWR(ratio)
            return TrainingLoadSummary(
                acute7DayLoad: acute7,
                chronic28DayBaseline: chronic28,
                acwrRatio: ratio,
                statusLabel: status,
                daily7Loads: real7,
                insightText: insight
            )
        }
        guard snapshot.activeCalories > 0 || snapshot.hasRealWorkout else {
            return TrainingLoadSummary(
                acute7DayLoad: 0,
                chronic28DayBaseline: 0,
                acwrRatio: 0,
                statusLabel: "等待同步负荷",
                daily7Loads: Array(repeating: 0, count: 7),
                insightText: "同步手表或读取 Apple 健康 28 日活动记录后生成真实训练负荷比。"
            )
        }
        let todayLoad = max(5.0, Double(snapshot.activeCalories) * 0.22)
        let daily7 = [0, 0, 0, 0, 0, 0, todayLoad.rounded()]
        return TrainingLoadSummary(
            acute7DayLoad: todayLoad.rounded(),
            chronic28DayBaseline: todayLoad.rounded(),
            acwrRatio: 1.0,
            statusLabel: "仅今日样本",
            daily7Loads: daily7,
            insightText: "当前仅有今日单日活动数据，累积多日同步或读取 Apple 健康后可计算 7/28 日负荷比。"
        )
    }

    private static func describeACWR(_ ratio: Double) -> (String, String) {
        switch ratio {
        case ..<0.80:
            return ("低于基准 · 恢复期", "过去 7 天运动量明显低于 28 天常态，适合轻松恢复或逐步加量。")
        case 0.80...1.25:
            return ("稳步提升 · 最佳区间", "7 日急性负荷与 28 日体能基线匹配良好（ACWR \(String(format: "%.2f", ratio))），能有效提升 VO2max 且不易受伤。")
        case 1.25...1.45:
            return ("高于基准 · 注意恢复", "近期训练强度上升较快，建议明天安排低强度步行并保证 ≥7.5 小时睡眠。")
        default:
            return ("过载风险 · 建议减量", "7 日负荷显著超过 28 日承受基线，请暂停高强度间歇，防范疲劳累积。")
        }
    }

    static func computeAnomalyRadar(night: SleepNightSummary?, snapshot: DailyHealthSnapshot) -> AnomalyRadarSummary {
        let rhrBase = snapshot.baselineRestingHR ?? 58.0
        let rhrLow = max(40, Int((rhrBase - 6).rounded()))
        let rhrHigh = Int((rhrBase + 7).rounded())
        let hrvBase = snapshot.baselineHRVMs ?? 60.0
        let hrvLow = max(22, Int((hrvBase - 14).rounded()))
        let hrvHigh = Int((hrvBase + 16).rounded())

        let hasRHR = snapshot.restingHeartRate > 0
        let hasHRV = snapshot.stress.hrvSDNNMs > 0
        let hasResp = night?.averageRespRateOptional != nil
        let hasSpO2 = snapshot.minSpO2 >= 50
        let hasSleep = night != nil && (night?.totalAsleepMinutes ?? 0) > 0

        let rhrOutlier = hasRHR && (snapshot.restingHeartRate > rhrHigh || snapshot.restingHeartRate < rhrLow)
        let hrvOutlier = hasHRV && (snapshot.stress.hrvSDNNMs < Double(hrvLow))
        let respVal = night?.averageRespRateOptional ?? 0
        let respOutlier = hasResp && (respVal >= 18.5 || respVal <= 10.5)
        let spo2Outlier = hasSpO2 && (snapshot.minSpO2 < 94)
        let awakeMins = night?.minutes(for: .awake) ?? 0
        let sleepOutlier = hasSleep && (awakeMins >= 45 || (night?.totalAsleepMinutes ?? 0) < 330)

        let checks: [VitalBaselineCheck] = [
            VitalBaselineCheck(
                id: "rhr",
                name: "静息心率",
                currentText: hasRHR ? "\(snapshot.restingHeartRate) bpm" : "--",
                baselineText: "\(rhrLow)–\(rhrHigh) bpm",
                isOutlier: rhrOutlier,
                note: !hasRHR ? "待同步" : (rhrOutlier ? "高于个人常态，留意熬夜或免疫应激" : "稳定在个人基线内")
            ),
            VitalBaselineCheck(
                id: "hrv",
                name: "夜间 HRV (SDNN)",
                currentText: hasHRV ? "\(Int(snapshot.stress.hrvSDNNMs.rounded())) ms" : "--",
                baselineText: "\(hrvLow)–\(hrvHigh) ms",
                isOutlier: hrvOutlier,
                note: !hasHRV ? "待同步夜间 RR 间期" : (hrvOutlier ? "副交感恢复偏弱，建议减少压力源" : "自主神经恢复正常")
            ),
            VitalBaselineCheck(
                id: "resp",
                name: "睡眠呼吸频率",
                currentText: hasResp ? String(format: "%.1f 次/分", respVal) : "--",
                baselineText: "12.0–17.5 次/分",
                isOutlier: respOutlier,
                note: !hasResp ? "待同步夜间呼吸率" : (respOutlier ? "夜间呼吸偏快，警惕呼吸道不适" : "呼吸节律平稳")
            ),
            VitalBaselineCheck(
                id: "spo2",
                name: "夜间最低血氧",
                currentText: hasSpO2 ? "\(snapshot.minSpO2)%" : "--",
                baselineText: "≥ 95%",
                isOutlier: spo2Outlier,
                note: !hasSpO2 ? "待同步血氧数据" : (spo2Outlier ? "夜间血氧出现短时偏低" : "血氧饱和度正常")
            ),
            VitalBaselineCheck(
                id: "sleep",
                name: "睡眠连续性",
                currentText: hasSleep ? "清醒 \(awakeMins) 分" : "--",
                baselineText: "≤ 35 分",
                isOutlier: sleepOutlier,
                note: !hasSleep ? "待同步手表睡眠" : (sleepOutlier ? "夜间觉醒偏多或总时长不足" : "睡眠结构连续")
            )
        ]

        let measuredCount = [hasRHR, hasHRV, hasResp, hasSpO2, hasSleep].filter { $0 }.count
        let flagged = checks.filter(\.isOutlier).count
        let level: AnomalyRadarSummary.AlertLevel
        let rec: String
        if measuredCount == 0 {
            level = .normal
            rec = "尚未同步到体征样本，请先连接 Redmi Watch 2 完成一次同步。"
        } else if flagged == 0 {
            level = .normal
            rec = "已采集的 \(measuredCount)/5 项体征均处于典型基线内（K65 无腕温传感器）。"
        } else if flagged == 1 {
            level = .watch
            rec = "有 1 项实测体征轻度偏离常态，今晚适当早睡并多补水观察。"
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
