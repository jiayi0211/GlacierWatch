import Foundation

/// GlacierWatch 手机端睡眠分期估算器（纯值计算，可运行于后台线程）
///
/// 背景（K65 v1.2.253 固件字符串取证）：手表只在 `/Sleepm/mis%d` 保存原始心率/血氧/体动，
/// 四分期由小米运动健康在手机/云端计算后经 `phone_set_sleep_result` 回写手表。
/// 脱离小米运动健康时，原始 SleepDetails 仅含入睡/起床事件与心率，没有任何原厂分期。
///
/// 红线：
/// 1. 结果一律标注为「GlacierWatch 估算分期」，与原厂分期字段严格隔离，绝不冒充手表原厂；
/// 2. 估算分期绝不写入 Apple 健康（HealthKit 仍只写原厂分期或入睡/醒来事件区间）；
/// 3. 心率覆盖不足、心率几乎恒定（信息量不足）时直接放弃估算，宁缺毋滥。
enum GlacierSleepStager {
    struct Estimate: Equatable, Sendable {
        let segments: [SleepSegment]
        /// 估算清醒总分钟数（含事件区间之间的真实清醒间隙）
        let awakeMinutes: Int
        /// 夜间（首末段之外）清醒次数
        let awakeEpisodes: Int
        let hrCoverage: Double
        let usedRR: Bool
        let usedMotion: Bool
        let note: String

        var asleepMinutes: Int {
            segments.filter { $0.stage != .awake }.reduce(0) { $0 + $1.durationMinutes }
        }
    }

    static let epochSeconds: TimeInterval = 300

    static func estimate(
        bedTime: Date,
        wakeTime: Date,
        sleepIntervals: [UnstagedSleepInterval],
        heartRateSamples: [TimedU8Sample],
        rrPackets: [SleepRRPacket],
        minuteRecords: [ParsedDailyMinuteRecord]
    ) -> Estimate? {
        let start = bedTime.timeIntervalSince1970
        let end = wakeTime.timeIntervalSince1970
        let span = end - start
        guard span >= 3600, span <= 16 * 3600 else { return nil }
        let n = Int((span / epochSeconds).rounded(.up))
        guard n >= 12 else { return nil }

        func epochIndex(_ t: TimeInterval) -> Int? {
            guard t >= start, t < end else { return nil }
            return min(n - 1, Int((t - start) / epochSeconds))
        }

        // 1. 心率：睡眠文件心率块优先，同一分钟内每分钟记录不重复计入
        var hrSum = [Double](repeating: 0, count: n)
        var hrCount = [Int](repeating: 0, count: n)
        var seenMinutes = Set<Int>()
        for s in heartRateSamples where s.value >= 30 && s.value <= 200 {
            guard let idx = epochIndex(s.timestamp) else { continue }
            let minuteKey = Int(s.timestamp / 60)
            guard !seenMinutes.contains(minuteKey) else { continue }
            seenMinutes.insert(minuteKey)
            hrSum[idx] += Double(s.value)
            hrCount[idx] += 1
        }

        // 2. 体动：每分钟步数（仅用步数，不猜测 activityLevel 的未验证语义）
        var steps = [Int](repeating: 0, count: n)
        var motionKnown = [Bool](repeating: false, count: n)
        for rec in minuteRecords {
            let t = TimeInterval(rec.timestamp)
            guard let idx = epochIndex(t) else { continue }
            if let hr = rec.heartRate, hr >= 30, hr <= 200 {
                let minuteKey = Int(t / 60)
                if !seenMinutes.contains(minuteKey) {
                    seenMinutes.insert(minuteKey)
                    hrSum[idx] += Double(hr)
                    hrCount[idx] += 1
                }
            }
            if let s = rec.steps {
                motionKnown[idx] = true
                steps[idx] += max(0, s)
            }
        }

        let coveredEpochs = hrCount.filter { $0 > 0 }.count
        let coverage = Double(coveredEpochs) / Double(n)
        guard coverage >= 0.5 else { return nil }

        // 缺失 epoch 用前后最近有效值线性插补（仅用于平滑特征，不额外宣称采样）
        var hr = [Double](repeating: .nan, count: n)
        for i in 0..<n where hrCount[i] > 0 { hr[i] = hrSum[i] / Double(hrCount[i]) }
        fillGaps(&hr)

        // 3. RR：每个 epoch 相邻间期 RMSSD（遇零值断点即重置，绝不跨缺口配对）
        var rrSqSum = [Double](repeating: 0, count: n)
        var rrPairs = [Int](repeating: 0, count: n)
        for pkt in rrPackets {
            guard let idx = epochIndex(pkt.timestamp) else { continue }
            var prev: Int? = nil
            for slot in pkt.slotsMs {
                guard let ms = slot, ms >= 300, ms <= 2000 else { prev = nil; continue }
                if let p = prev, abs(ms - p) <= 250 {
                    let d = Double(ms - p)
                    rrSqSum[idx] += d * d
                    rrPairs[idx] += 1
                }
                prev = ms
            }
        }
        var rmssd = [Double](repeating: .nan, count: n)
        for i in 0..<n where rrPairs[i] >= 20 { rmssd[i] = (rrSqSum[i] / Double(rrPairs[i])).squareRoot() }
        let rrEpochs = rmssd.filter { !$0.isNaN }.count
        let usedRR = Double(rrEpochs) >= Double(n) * 0.3
        if usedRR { fillGaps(&rmssd) }

        // 4. 特征：平滑心率相对整夜基线的稳健 z 值 + 心率波动度
        let hrSmooth = movingAverage(hr, radius: 1)
        let hrSorted = hrSmooth.sorted()
        let hrMedian = percentile(hrSorted, 0.5)
        let hrIQR = percentile(hrSorted, 0.75) - percentile(hrSorted, 0.25)
        var variability = [Double](repeating: 0, count: n)
        for i in 0..<n {
            let a = i > 0 ? abs(hr[i] - hr[i - 1]) : 0
            let b = i < n - 1 ? abs(hr[i + 1] - hr[i]) : 0
            variability[i] = (a + b) / 2
        }
        variability = movingAverage(variability, radius: 1)
        let varSorted = variability.sorted()
        let varMedian = percentile(varSorted, 0.5)
        let varIQR = percentile(varSorted, 0.75) - percentile(varSorted, 0.25)
        // 整夜心率几乎恒定 → 信息量不足以区分分期，放弃估算
        guard hrIQR >= 1.0 || varIQR >= 0.5 || usedRR else { return nil }
        let hrSpread = max(2.0, hrIQR)
        let varSpread = max(0.5, varIQR)

        var rrZ = [Double](repeating: 0, count: n)
        if usedRR {
            let rs = rmssd.sorted()
            let rMed = percentile(rs, 0.5)
            let rSpread = max(3.0, percentile(rs, 0.75) - percentile(rs, 0.25))
            for i in 0..<n { rrZ[i] = (rmssd[i] - rMed) / rSpread }
        }

        // 5. 清醒判定：事件区间之外为真实清醒；区间内依据体动或心率骤升
        var stage = [SleepStageKind](repeating: .core, count: n)
        var isAwake = [Bool](repeating: false, count: n)
        for i in 0..<n {
            let epochStart = start + Double(i) * epochSeconds
            let epochEnd = min(end, epochStart + epochSeconds)
            if !sleepIntervals.isEmpty {
                // 仅当整个 epoch 完全落在事件睡眠区间之外才强制清醒；部分重叠交由后续精确裁切处理短间隙
                let overlaps = sleepIntervals.contains {
                    $0.end.timeIntervalSince1970 > epochStart && $0.start.timeIntervalSince1970 < epochEnd
                }
                if !overlaps { isAwake[i] = true; continue }
            }
            let z = (hrSmooth[i] - hrMedian) / hrSpread
            if motionKnown[i] && steps[i] >= 12 {
                isAwake[i] = true
            } else if motionKnown[i] && steps[i] >= 3 && z >= 0.8 {
                isAwake[i] = true
            } else if z >= 2.5 && (variability[i] - varMedian) / varSpread >= 1.0 {
                isAwake[i] = true
            }
        }

        let sleepIdx = (0..<n).filter { !isAwake[$0] }
        guard sleepIdx.count >= 12 else { return nil }
        let onset = sleepIdx.first ?? 0
        let lastSleep = sleepIdx.last ?? (n - 1)
        let sleepSpan = Double(max(1, lastSleep - onset))

        // 6. 深睡 / REM 评分：心率低+波动小+前半夜 → 深睡；心率偏高+波动大+后半夜 → REM
        var deepScore = [Double](repeating: -.infinity, count: n)
        var remScore = [Double](repeating: -.infinity, count: n)
        for i in sleepIdx {
            let z = (hrSmooth[i] - hrMedian) / hrSpread
            let vz = (variability[i] - varMedian) / varSpread
            let frac = Double(i - onset) / sleepSpan
            if z <= 0.3 {
                deepScore[i] = -z - 0.6 * vz + 1.2 * (1 - frac) + 0.5 * rrZ[i] - (frac > 0.75 ? 1.0 : 0)
            }
            let minutesSinceOnset = Double(i - onset) * epochSeconds / 60
            if z >= -0.5 && minutesSinceOnset >= 60 {
                remScore[i] = 0.7 * z + 0.8 * vz + 1.2 * frac - 0.3 * rrZ[i]
            }
        }

        // 以成人典型比例为 epoch 配额（深睡约 18%、REM 约 22%，向下取整；事件裁切后为近似比例，非严格上限），
        // 只从合格候选中按评分择优，候选不足不硬凑
        let deepQuota = Int((Double(sleepIdx.count) * 0.18).rounded(.down))
        let remQuota = Int((Double(sleepIdx.count) * 0.22).rounded(.down))
        let deepPicks = sleepIdx.filter { deepScore[$0].isFinite }
            .sorted { deepScore[$0] > deepScore[$1] }
            .prefix(deepQuota)
        for i in deepPicks { stage[i] = .deep }
        let remPicks = sleepIdx.filter { remScore[$0].isFinite && stage[$0] != .deep }
            .sorted { remScore[$0] > remScore[$1] }
            .prefix(remQuota)
        for i in remPicks { stage[i] = .rem }
        for i in 0..<n where isAwake[i] { stage[i] = .awake }

        // 7. 平滑：短于 10 分钟的深睡/REM 碎片并入相邻浅睡（清醒段保留真实最短 5 分钟）
        for _ in 0..<2 {
            var i = 0
            while i < n {
                var j = i
                while j + 1 < n && stage[j + 1] == stage[i] { j += 1 }
                if (stage[i] == .deep || stage[i] == .rem) && (j - i + 1) < 2 {
                    for k in i...j { stage[k] = .core }
                }
                i = j + 1
            }
        }

        // 8. 合并为连续分段（末段裁剪到真实起床时间）
        var segments: [SleepSegment] = []
        var runStart = 0
        for i in 1...n {
            if i == n || stage[i] != stage[runStart] {
                let s = Date(timeIntervalSince1970: start + Double(runStart) * epochSeconds)
                let e = Date(timeIntervalSince1970: min(end, start + Double(i) * epochSeconds))
                if e > s { segments.append(SleepSegment(stage: stage[runStart], start: s, end: e)) }
                runStart = i
            }
        }
        // 入睡/醒来事件边界为真实证据：按事件区间精确裁切，区间外一律清醒，不受 5 分钟 epoch 粒度影响
        if !sleepIntervals.isEmpty {
            segments = clip(segments, to: sleepIntervals)
        }
        guard Set(segments.map(\.stage)).count >= 2 else { return nil }

        let awakeMins = segments.filter { $0.stage == .awake }.reduce(0) { $0 + $1.durationMinutes }
        var episodes = 0
        for (idx, seg) in segments.enumerated() where seg.stage == .awake && idx > 0 && idx < segments.count - 1 {
            episodes += 1
        }
        let usedMotion = motionKnown.contains(true)
        var inputs = ["心率"]
        if usedRR { inputs.append("RR 间期") }
        if usedMotion { inputs.append("体动") }
        let note = "GlacierWatch 估算分期（依据手表实测\(inputs.joined(separator: "+"))，心率覆盖 \(Int((coverage * 100).rounded()))%）：非原厂、非医学诊断，不写入 Apple 健康"

        return Estimate(
            segments: segments,
            awakeMinutes: awakeMins,
            awakeEpisodes: episodes,
            hrCoverage: coverage,
            usedRR: usedRR,
            usedMotion: usedMotion,
            note: note
        )
    }

    // MARK: - Helpers

    /// 将估算分段按事件睡眠区间精确裁切：区间内保留估算分期，区间外改为清醒，并合并相邻同类段
    private static func clip(_ segments: [SleepSegment], to intervals: [UnstagedSleepInterval]) -> [SleepSegment] {
        let sortedIntervals = intervals.sorted { $0.start < $1.start }
        var pieces: [(SleepStageKind, Date, Date)] = []
        for seg in segments {
            var cursor = seg.start
            if seg.stage != .awake {
                for iv in sortedIntervals where iv.end > seg.start && iv.start < seg.end {
                    let s = Swift.max(seg.start, iv.start)
                    let e = Swift.min(seg.end, iv.end)
                    if s > cursor { pieces.append((.awake, cursor, s)) }
                    if e > s { pieces.append((seg.stage, s, e)) }
                    cursor = Swift.max(cursor, e)
                }
            }
            if seg.end > cursor { pieces.append((.awake, cursor, seg.end)) }
        }
        var merged: [(SleepStageKind, Date, Date)] = []
        for p in pieces where p.2 > p.1 {
            if let last = merged.last, last.0 == p.0, last.2 >= p.1 {
                merged[merged.count - 1] = (last.0, last.1, Swift.max(last.2, p.2))
            } else {
                merged.append(p)
            }
        }
        return merged.map { SleepSegment(stage: $0.0, start: $0.1, end: $0.2) }
    }

    private static func fillGaps(_ values: inout [Double]) {
        let n = values.count
        guard let firstValid = values.firstIndex(where: { !$0.isNaN }) else { return }
        for i in 0..<firstValid { values[i] = values[firstValid] }
        var last = firstValid
        var i = firstValid + 1
        while i < n {
            if values[i].isNaN {
                var j = i
                while j < n && values[j].isNaN { j += 1 }
                if j == n {
                    for k in i..<n { values[k] = values[last] }
                } else {
                    let a = values[last]
                    let b = values[j]
                    let gap = Double(j - last)
                    for k in i..<j { values[k] = a + (b - a) * Double(k - last) / gap }
                }
                i = j
            } else {
                last = i
                i += 1
            }
        }
    }

    private static func movingAverage(_ values: [Double], radius: Int) -> [Double] {
        let n = values.count
        guard n > 0, radius > 0 else { return values }
        var out = [Double](repeating: 0, count: n)
        for i in 0..<n {
            let lo = max(0, i - radius)
            let hi = min(n - 1, i + radius)
            var sum = 0.0
            for k in lo...hi { sum += values[k] }
            out[i] = sum / Double(hi - lo + 1)
        }
        return out
    }

    private static func percentile(_ sorted: [Double], _ p: Double) -> Double {
        guard !sorted.isEmpty else { return 0 }
        let pos = p * Double(sorted.count - 1)
        let lo = Int(pos.rounded(.down))
        let hi = min(sorted.count - 1, lo + 1)
        let w = pos - Double(lo)
        return sorted[lo] * (1 - w) + sorted[hi] * w
    }
}
