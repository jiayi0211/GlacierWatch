import Foundation

/// iPhone 端带严格科学质量门槛的健康信号精算引擎（阶段 1，纯值计算、可安全运行于后台线程）
/// 核心红线：
/// 1. 血氧：统一 50..100% 有效范围（不静默丢弃重度低氧）；仅在时间连续片段内做短窗 Hampel 去单点毛刺；
///    高分辨率 ODI 必须基于真实连续洁净覆盖时长（>=2h 且 >=480 点）与 O(n) 滑窗计算，间断处重置事件，不拿运动嫌疑样本凑数。
/// 2. HRV：保留 Type 1 RR 原始槽位（0 -> nil 断点），严禁跨零值/伪影/窗口边界拼接 RMSSD；SDNN 分母固定为 N-1；
///    分离“有真实 RR 来源”与“满足 HealthKit SDNN 写入资格”，并记录合格测量窗口起止时间。
/// 3. 睡眠：同夜才融合 Details 与 Stages；原始分期码只映射一次；消除重叠段；无分期时不捏造浅睡、缺血氧时不捏造 97%。
/// 4. 日常补丁：严格按今日日期边界过滤，绝不把昨日汇总或历史分钟数据升级为“今日真机数据”。
enum HealthSignalRefinementEngine {

    // MARK: - 1. Oxygen Anti-Artifact Engine

    enum OxygenSampleQuality: String, Codable, Equatable, Sendable {
        case valid
        case artifactReplaced
        case motionSuspect
        case outOfRange
    }

    struct RefinedOxygenSample: Equatable, Codable, Sendable {
        let timestamp: TimeInterval
        let rawValue: Int
        let filteredValue: Int
        let quality: OxygenSampleQuality
        /// 独立记录是否被 Hampel 去噪替换（确保运动嫌疑点即使去噪也绝不升级为洁净样本！）
        let wasArtifactReplaced: Bool
        /// 连续洁净分段标识（任何被排除点或采样间断都会递增分段号，绝不跨越被排除点拼接时间线）
        let cleanSegmentID: Int?
    }

    enum ODIResolutionMode: String, Codable, Equatable, Sendable {
        case unavailable
        case lowResolutionCountOnly
        case experimentalHighRes
    }

    struct OxygenAnalysis: Equatable, Codable, Sendable {
        let samples: [RefinedOxygenSample]
        let medianIntervalSeconds: Double
        let contiguousCleanCoverageHours: Double
        let filteredAverage: Int?
        let filteredMin: Int?
        let filteredMax: Int?
        let latestFiltered: Int?
        let artifactCount: Int
        let motionSuspectCount: Int
        let odiResolutionMode: ODIResolutionMode
        /// 仅在真实连续洁净覆盖时长 >= 2h、洁净点数 >= 480 且中位间隔 <= 15s 时输出实验性 ODI-3%/4%
        let odi3PerHour: Double?
        let odi4PerHour: Double?
        /// 分钟级/间歇采样时诚实输出低分辨率低氧片段计数（绝不插值冒充临床 10s ODI）
        let lowResDesaturationEpisodes: Int
        let below90SampleCount: Int
        let resolutionNote: String

        var hasValidData: Bool { filteredAverage != nil }
    }

    static func analyzeOxygen(
        samples rawInputs: [TimedU8Sample],
        minuteActivity: [ParsedDailyMinuteRecord] = []
    ) -> OxygenAnalysis {
        // 按时间排序并对相同时间戳去重（保留最后一条）
        let sortedRaw = rawInputs.sorted { $0.timestamp < $1.timestamp }
        var sorted: [TimedU8Sample] = []
        sorted.reserveCapacity(sortedRaw.count)
        for item in sortedRaw {
            if let last = sorted.last, last.timestamp == item.timestamp {
                sorted[sorted.count - 1] = item
            } else {
                sorted.append(item)
            }
        }

        guard !sorted.isEmpty else {
            return OxygenAnalysis(
                samples: [],
                medianIntervalSeconds: 0,
                contiguousCleanCoverageHours: 0,
                filteredAverage: nil,
                filteredMin: nil,
                filteredMax: nil,
                latestFiltered: nil,
                artifactCount: 0,
                motionSuspectCount: 0,
                odiResolutionMode: .unavailable,
                odi3PerHour: nil,
                odi4PerHour: nil,
                lowResDesaturationEpisodes: 0,
                below90SampleCount: 0,
                resolutionNote: "暂无原始血氧采样"
            )
        }

        // 建立分钟时间戳 -> 活动度索引，用于标记运动干扰嫌疑
        var motionByMinute: [Int: Bool] = [:]
        for rec in minuteActivity {
            let minuteBucket = Int(rec.timestamp / 60)
            let highMotion = (rec.steps ?? 0) >= 12 || ((rec.activityLevel ?? 0) >= 3 && (rec.activityLevel ?? 0) <= 5)
            if highMotion {
                motionByMinute[minuteBucket] = true
            }
        }

        // 1) 统一与解析器一致的 50...100% 有效范围（不静默屏蔽 50...59% 重度低氧！）
        var qualities: [OxygenSampleQuality] = []
        qualities.reserveCapacity(sorted.count)
        var motionSuspectCount = 0

        for s in sorted {
            if s.value < 50 || s.value > 100 {
                qualities.append(.outOfRange)
            } else if motionByMinute[Int(s.timestamp / 60.0)] == true {
                qualities.append(.motionSuspect)
                motionSuspectCount += 1
            } else {
                qualities.append(.valid)
            }
        }

        // 预估有效采样中位间隔，用于切分时间连续片段（防止 Hampel 跨小时/跨夜平滑）
        var rawIntervals: [Double] = []
        var prevValidTS: TimeInterval? = nil
        for i in 0..<sorted.count where qualities[i] != .outOfRange {
            if let prev = prevValidTS {
                let dt = sorted[i].timestamp - prev
                if dt > 0 && dt <= 3600 { rawIntervals.append(dt) }
            }
            prevValidTS = sorted[i].timestamp
        }
        let estDt = rawIntervals.isEmpty ? 60.0 : median(rawIntervals)
        let hampelMaxGap = max(180.0, 3.0 * estDt)

        // 2) 仅在时间连续片段内执行短窗 Hampel + 中值抗单点毛刺（绝不跨大间断，绝不删除 >=2 连续低氧点！）
        let n = sorted.count
        var filteredValues = sorted.map(\.value)
        var replacedFlags = [Bool](repeating: false, count: n)
        var artifactCount = 0
        let halfWindow = 2

        if n >= 3 {
            var segStart = 0
            while segStart < n {
                var segEnd = segStart
                while segEnd + 1 < n {
                    let gap = sorted[segEnd + 1].timestamp - sorted[segEnd].timestamp
                    if gap > hampelMaxGap { break }
                    segEnd += 1
                }

                if segEnd - segStart + 1 >= 3 {
                    for i in segStart...segEnd {
                        guard qualities[i] == .valid || qualities[i] == .motionSuspect else { continue }
                        let lo = max(segStart, i - halfWindow)
                        let hi = min(segEnd, i + halfWindow)
                        var windowVals: [Double] = []
                        for j in lo...hi where qualities[j] != .outOfRange {
                            windowVals.append(Double(sorted[j].value))
                        }
                        guard windowVals.count >= 3 else { continue }

                        let med = median(windowVals)
                        let absDevs = windowVals.map { abs($0 - med) }
                        let mad = median(absDevs)
                        let threshold = max(3.0, 3.0 * 1.4826 * mad)
                        let cur = Double(sorted[i].value)

                        if abs(cur - med) > threshold {
                            // 关键保护：检查同一连续片内左右紧邻有效点是否同向持续偏低，若是持续低氧段绝对保留！
                            let prevVal: Double? = (i > segStart && qualities[i - 1] != .outOfRange) ? Double(sorted[i - 1].value) : nil
                            let nextVal: Double? = (i < segEnd && qualities[i + 1] != .outOfRange) ? Double(sorted[i + 1].value) : nil

                            let sameSidePrev = prevVal.map { (cur < med && $0 <= med - 2.5) || (cur > med && $0 >= med + 2.5) } ?? false
                            let sameSideNext = nextVal.map { (cur < med && $0 <= med - 2.5) || (cur > med && $0 >= med + 2.5) } ?? false

                            if !sameSidePrev && !sameSideNext {
                                filteredValues[i] = Int(med.rounded())
                                replacedFlags[i] = true
                                // R4 修复：仅静止 valid 点去噪后标记 .artifactReplaced；motionSuspect 保持 .motionSuspect 绝不晋升洁净池！
                                if qualities[i] == .valid {
                                    qualities[i] = .artifactReplaced
                                }
                                artifactCount += 1
                            }
                        }
                    }
                }
                segStart = segEnd + 1
            }
        }

        // R4 修复：在过滤之前为原始序列分配连续洁净段 ID，遇到任何被排除点（motionSuspect/outOfRange）或大间断立即切段！
        var refined: [RefinedOxygenSample] = []
        refined.reserveCapacity(n)
        var currentCleanSeg = 0
        var inCleanRun = false
        var lastCleanTS: TimeInterval? = nil

        for i in 0..<n {
            let q = qualities[i]
            let isClean = (q == .valid || q == .artifactReplaced)
            let segID: Int?
            if isClean {
                if !inCleanRun {
                    currentCleanSeg += 1
                    inCleanRun = true
                } else if let prev = lastCleanTS, (sorted[i].timestamp - prev) > 60.0 {
                    currentCleanSeg += 1
                }
                lastCleanTS = sorted[i].timestamp
                segID = currentCleanSeg
            } else {
                // 被排除点（运动嫌疑或越界）强制打断连续段，绝不跨越被排除点拼接时间线
                inCleanRun = false
                lastCleanTS = nil
                segID = nil
            }
            refined.append(RefinedOxygenSample(
                timestamp: sorted[i].timestamp,
                rawValue: sorted[i].value,
                filteredValue: filteredValues[i],
                quality: q,
                wasArtifactReplaced: replacedFlags[i],
                cleanSegmentID: segID
            ))
        }

        let cleanSamples = refined.filter { $0.cleanSegmentID != nil }
        let motionOnlySamples = refined.filter { $0.quality == .motionSuspect }

        // 若完全没有洁净静止点，仅提供带警示的运动嫌疑展示统计，严禁进入 ODI 计算
        if cleanSamples.isEmpty {
            guard !motionOnlySamples.isEmpty else {
                return OxygenAnalysis(
                    samples: refined,
                    medianIntervalSeconds: 0,
                    contiguousCleanCoverageHours: 0,
                    filteredAverage: nil,
                    filteredMin: nil,
                    filteredMax: nil,
                    latestFiltered: nil,
                    artifactCount: artifactCount,
                    motionSuspectCount: motionSuspectCount,
                    odiResolutionMode: .unavailable,
                    odi3PerHour: nil,
                    odi4PerHour: nil,
                    lowResDesaturationEpisodes: 0,
                    below90SampleCount: 0,
                    resolutionNote: "血氧样本全部超出有效范围 (50–100%)"
                )
            }
            let vals = motionOnlySamples.map(\.filteredValue)
            let avg = Int((Double(vals.reduce(0, +)) / Double(vals.count)).rounded())
            return OxygenAnalysis(
                samples: refined,
                medianIntervalSeconds: estDt,
                contiguousCleanCoverageHours: 0,
                filteredAverage: avg,
                filteredMin: vals.min(),
                filteredMax: vals.max(),
                latestFiltered: motionOnlySamples.last?.filteredValue,
                artifactCount: artifactCount,
                motionSuspectCount: motionSuspectCount,
                odiResolutionMode: .unavailable,
                odi3PerHour: nil,
                odi4PerHour: nil,
                lowResDesaturationEpisodes: 0,
                below90SampleCount: vals.filter { $0 < 90 }.count,
                resolutionNote: "所有血氧样本均处于高活动干扰区间（仅供参考，已禁用 ODI）"
            )
        }

        // 计算洁净样本真实间隔与真实连续覆盖时长（严格基于 cleanSegmentID 同段累加，绝不跨越被排除点或间断！）
        var cleanIntervals: [Double] = []
        var contiguousCleanSec: Double = 0
        if cleanSamples.count >= 2 {
            for i in 1..<cleanSamples.count {
                let dt = cleanSamples[i].timestamp - cleanSamples[i - 1].timestamp
                if dt > 0 && dt <= 3600 {
                    cleanIntervals.append(dt)
                }
                if cleanSamples[i].cleanSegmentID == cleanSamples[i - 1].cleanSegmentID && dt > 0 && dt <= 60.0 {
                    contiguousCleanSec += dt
                }
            }
        }
        let medianDt = cleanIntervals.isEmpty ? 60.0 : median(cleanIntervals)
        let coveredCleanHours = contiguousCleanSec / 3600.0

        let vals = cleanSamples.map(\.filteredValue)
        let avg = Int((Double(vals.reduce(0, +)) / Double(vals.count)).rounded())
        let minV = vals.min()
        let maxV = vals.max()
        let latestV = cleanSamples.last?.filteredValue
        let below90 = vals.filter { $0 < 90 }.count

        // 严格 ODI 分辨率与真实覆盖率门控：中位间隔 <= 15s、连续洁净覆盖 >= 2.0h、洁净样本 >= 480 点
        if medianDt <= 15.0 && coveredCleanHours >= 2.0 && cleanSamples.count >= 480 {
            let odi3Count = countHighResDesaturations(cleanSamples, dropThreshold: 3, minDurationSec: 10.0, maxGapSec: 60.0)
            let odi4Count = countHighResDesaturations(cleanSamples, dropThreshold: 4, minDurationSec: 10.0, maxGapSec: 60.0)
            let odi3 = (Double(odi3Count) / coveredCleanHours * 10.0).rounded() / 10.0
            let odi4 = (Double(odi4Count) / coveredCleanHours * 10.0).rounded() / 10.0
            return OxygenAnalysis(
                samples: refined,
                medianIntervalSeconds: medianDt,
                contiguousCleanCoverageHours: (coveredCleanHours * 100.0).rounded() / 100.0,
                filteredAverage: avg,
                filteredMin: minV,
                filteredMax: maxV,
                latestFiltered: latestV,
                artifactCount: artifactCount,
                motionSuspectCount: motionSuspectCount,
                odiResolutionMode: .experimentalHighRes,
                odi3PerHour: odi3,
                odi4PerHour: odi4,
                lowResDesaturationEpisodes: odi3Count,
                below90SampleCount: below90,
                resolutionNote: String(format: "实验性高分辨率血氧 ODI 估计 (间隔 %ds · 连续覆盖 %.1fh)", Int(medianDt.rounded()), coveredCleanHours)
            )
        } else {
            let baseline = Int(median(vals.map(Double.init)).rounded())
            let episodes = countLowResDesaturationEpisodes(cleanSamples, baseline: baseline, maxGapSec: max(300.0, 3.0 * medianDt))
            return OxygenAnalysis(
                samples: refined,
                medianIntervalSeconds: medianDt,
                contiguousCleanCoverageHours: (coveredCleanHours * 100.0).rounded() / 100.0,
                filteredAverage: avg,
                filteredMin: minV,
                filteredMax: maxV,
                latestFiltered: latestV,
                artifactCount: artifactCount,
                motionSuspectCount: motionSuspectCount,
                odiResolutionMode: .lowResolutionCountOnly,
                odi3PerHour: nil,
                odi4PerHour: nil,
                lowResDesaturationEpisodes: episodes,
                below90SampleCount: below90,
                resolutionNote: "抗伪影平滑血氧（采样间隔约 \(Int(medianDt.rounded()))s，低分辨率口径不计算临床 ODI）"
            )
        }
    }

    /// O(n) 滑动时间窗 + 计数桶 75 分位基线血氧下降检测（任何 > maxGapSec 的采样间断立即重置事件）
    private static func countHighResDesaturations(
        _ samples: [RefinedOxygenSample],
        dropThreshold: Int,
        minDurationSec: TimeInterval,
        maxGapSec: TimeInterval
    ) -> Int {
        guard samples.count >= 4 else { return 0 }
        var count = 0
        var inEvent = false
        var eventStart: TimeInterval = 0
        var eventCounted = false

        // SpO2 值域 50...100，用固定 101 槽计数桶实现 O(1) 增删 + O(1) 精确 75 分位查询（总复杂度 O(n)）
        var freq = [Int](repeating: 0, count: 101)
        var winCount = 0
        var left = 0

        for i in 0..<samples.count {
            let t = samples[i].timestamp
            let segmentChanged = i > 0 && (
                samples[i].cleanSegmentID != samples[i - 1].cleanSegmentID
                    || (t - samples[i - 1].timestamp) > maxGapSec
            )
            if segmentChanged {
                // 采样间断或跨过被排除点：清空事件并重置滑窗基线
                inEvent = false
                eventCounted = false
                while left < i {
                    let oldVal = max(0, min(100, samples[left].filteredValue))
                    freq[oldVal] -= 1
                    winCount -= 1
                    left += 1
                }
            }

            let curVal = max(0, min(100, samples[i].filteredValue))
            freq[curVal] += 1
            winCount += 1

            while left <= i && (t - samples[left].timestamp) > 120.0 {
                let oldVal = max(0, min(100, samples[left].filteredValue))
                freq[oldVal] -= 1
                winCount -= 1
                left += 1
            }

            guard winCount > 0 else { continue }
            let targetRank = min(winCount - 1, Int(Double(winCount) * 0.75))
            var acc = 0
            var base = curVal
            for v in 0...100 {
                let c = freq[v]
                if c == 0 { continue }
                acc += c
                if acc > targetRank {
                    base = v
                    break
                }
            }

            let drop = base - curVal
            if drop >= dropThreshold {
                if !inEvent {
                    inEvent = true
                    eventStart = t
                    eventCounted = false
                }
                if !eventCounted && (t - eventStart) >= minDurationSec {
                    count += 1
                    eventCounted = true
                }
            } else {
                inEvent = false
                eventCounted = false
            }
        }
        return count
    }

    private static func countLowResDesaturationEpisodes(
        _ samples: [RefinedOxygenSample],
        baseline: Int,
        maxGapSec: TimeInterval
    ) -> Int {
        let dropLevel = min(baseline - 3, 93)
        var episodes = 0
        var inEpisode = false
        for i in 0..<samples.count {
            // R4 修复：低分辨率低氧片段同样必须在 cleanSegmentID 变化（跨被排除点）或时间间断处重置，绝不跨运动/无效点合并片段！
            if i > 0 && (
                samples[i].cleanSegmentID != samples[i - 1].cleanSegmentID
                    || (samples[i].timestamp - samples[i - 1].timestamp) > maxGapSec
            ) {
                inEpisode = false
            }
            let s = samples[i]
            if s.filteredValue <= dropLevel || s.filteredValue < 90 {
                if !inEpisode {
                    episodes += 1
                    inEpisode = true
                }
            } else {
                inEpisode = false
            }
        }
        return episodes
    }

    // MARK: - 2. True Nocturnal HRV Engine (Type 1 RR Intervals Only)

    struct HRVWindowMetrics: Equatable, Codable, Sendable {
        let startTimestamp: TimeInterval
        let endTimestamp: TimeInterval
        let durationSeconds: TimeInterval
        let validBeatCount: Int
        let rejectedBeatCount: Int
        let adjacentPairCount: Int
        let artifactRatio: Double
        /// 窗口内及其所在包此前未出现未知时长零值缺口，时间起止坐标严格可信
        let isClockTrusted: Bool
        /// 完整 5 分钟窗（时间可信 + 覆盖 >= 285s + >= 120 搏 + 伪影率 <= 25%）
        let isFullFiveMinWindow: Bool
        let sdnnMs: Double
        let rmssdMs: Double
    }

    struct HRVAnalysis: Equatable, Codable, Sendable {
        let isAvailable: Bool
        /// 应用内展示的合格窗口 SDNN 中位数汇总（每个窗口分母固定 N-1）；绝不直接当作单窗口 HealthKit 写入值
        let sdnnMs: Double?
        /// 专供 HealthKit 写入的单窗口同源 SDNN（直接取自选中的 `bestHKWindow`，与 `representativeWindowStart/End` 严格一致）
        let healthKitSDNNMs: Double?
        /// 合格窗口严格相邻 RMSSD 的中位数汇总（严禁跨零值/伪影/包边界拼接）
        let rmssdMs: Double?
        let validBeatCount: Int
        let rejectedBeatCount: Int
        let adjacentPairCount: Int
        let fullFiveMinWindowCount: Int
        let windows: [HRVWindowMetrics]
        /// 严格 HealthKit SDNN 写入资格（需完整未截断文件 + 时间轴可信的单一合格窗口 >=60 搏/覆盖 >=120s/伪影率 <=25%/单窗 SDNN 5..300ms）
        let isHealthKitEligible: Bool
        /// 代表性合格测量窗口起止时间（与 `healthKitSDNNMs` 严格同源）
        let representativeWindowStart: Date?
        let representativeWindowEnd: Date?
        let sourceFileIDHex: String?
        let note: String

        static func unavailable(reason: String) -> HRVAnalysis {
            HRVAnalysis(
                isAvailable: false,
                sdnnMs: nil,
                healthKitSDNNMs: nil,
                rmssdMs: nil,
                validBeatCount: 0,
                rejectedBeatCount: 0,
                adjacentPairCount: 0,
                fullFiveMinWindowCount: 0,
                windows: [],
                isHealthKitEligible: false,
                representativeWindowStart: nil,
                representativeWindowEnd: nil,
                sourceFileIDHex: nil,
                note: reason
            )
        }
    }

    static func analyzeHRV(
        rrPackets: [SleepRRPacket],
        sourceFileIDHex: String? = nil,
        isFromTruncatedFile: Bool = false
    ) -> HRVAnalysis {
        guard !rrPackets.isEmpty else {
            return .unavailable(reason: "原始文件未包含 Type 1 RR 间期，不从分钟心率伪造 HRV")
        }

        let sortedPackets = rrPackets.sorted { $0.timestamp < $1.timestamp }
        var totalValidBeats = 0
        var totalRejectedBeats = 0
        var totalAdjacentPairs = 0
        var windows: [HRVWindowMetrics] = []

        // 逐个 RR 包独立清洗与切窗（保留原始槽位 nil 断点，绝不跨零值、伪影或包边界配对！）
        for packet in sortedPackets {
            let slots = packet.slotsMs
            guard !slots.isEmpty else { continue }

            // Step A: 生理边界过滤 300..2000ms（原始 nil 保持 nil 断点）
            let stage1: [Int?] = slots.map { opt in
                guard let ms = opt, (300...2000).contains(ms) else { return nil }
                return ms
            }

            // Step B: 局部稳健中位数 ±20% 伪影剔除（邻域仅在无断裂或有限窗内参考，剔除点置 nil）
            var cleaned: [Int?] = Array(repeating: nil, count: stage1.count)
            for i in 0..<stage1.count {
                guard let val = stage1[i] else { continue }
                let lo = max(0, i - 3)
                let hi = min(stage1.count - 1, i + 3)
                var neighbors: [Double] = []
                for j in lo...hi where j != i {
                    if let nv = stage1[j] { neighbors.append(Double(nv)) }
                }
                if neighbors.count >= 2 {
                    let localMed = median(neighbors)
                    if abs(Double(val) - localMed) > 0.20 * localMed {
                        cleaned[i] = nil
                    } else {
                        cleaned[i] = val
                    }
                } else {
                    cleaned[i] = val
                }
            }

            // Step C: 在当前包内按 <= 5 分钟 (300_000 ms) 切窗
            // R1 修复：packetClockTrusted 贯穿整个包，一旦遇到未知时长的原始零值槽位即永久置 false（直至下一个带新包时间锚点的包）
            var packetClockTrusted = true
            var winStart = packet.timestamp
            var winClockTrusted = true
            var winValidMs = 0
            var winClockOffsetMs = 0
            var winBeats: [Double] = []
            var winSqDiffs: [Double] = []
            var winRejected = 0
            var prevIndexInWindow: Int? = nil

            func flushWindow() {
                let totalSlots = winBeats.count + winRejected
                let artifactRatio = totalSlots > 0 ? Double(winRejected) / Double(totalSlots) : 1.0
                let durSec = Double(winValidMs) / 1000.0
                if winBeats.count >= 20 && winSqDiffs.count >= 15 {
                    let sdnn = sampleStandardDeviation(winBeats)
                    let rmssd = sqrt(winSqDiffs.reduce(0, +) / Double(winSqDiffs.count))
                    let isFull = winClockTrusted && durSec >= 285.0 && winBeats.count >= 120 && artifactRatio <= 0.25
                    let endTs = winStart + max(durSec, Double(winClockOffsetMs) / 1000.0)
                    windows.append(HRVWindowMetrics(
                        startTimestamp: winStart,
                        endTimestamp: endTs,
                        durationSeconds: (durSec * 10.0).rounded() / 10.0,
                        validBeatCount: winBeats.count,
                        rejectedBeatCount: winRejected,
                        adjacentPairCount: winSqDiffs.count,
                        artifactRatio: (artifactRatio * 1000.0).rounded() / 1000.0,
                        isClockTrusted: winClockTrusted,
                        isFullFiveMinWindow: isFull,
                        sdnnMs: (sdnn * 10.0).rounded() / 10.0,
                        rmssdMs: (rmssd * 10.0).rounded() / 10.0
                    ))
                    totalValidBeats += winBeats.count
                    totalAdjacentPairs += winSqDiffs.count
                }
                totalRejectedBeats += winRejected
                winBeats.removeAll(keepingCapacity: true)
                winSqDiffs.removeAll(keepingCapacity: true)
                winValidMs = 0
                winClockOffsetMs = 0
                winRejected = 0
                winClockTrusted = packetClockTrusted
                prevIndexInWindow = nil
            }

            for i in 0..<cleaned.count {
                if winClockOffsetMs >= 300_000 && (!winBeats.isEmpty || winRejected > 0) {
                    let advanceSec = Double(winClockOffsetMs) / 1000.0
                    flushWindow()
                    winStart += advanceSec
                    winClockTrusted = packetClockTrusted
                }

                if let cur = cleaned[i] {
                    winBeats.append(Double(cur))
                    // P0-1 核心红线：仅当本窗口内紧邻上一原始索引 (i - 1) 同样有效且未被剔除（无 0 值或伪影断点）时才算差值！
                    if let prevIdx = prevIndexInWindow, prevIdx == i - 1, let prev = cleaned[i - 1] {
                        let diff = Double(cur - prev)
                        winSqDiffs.append(diff * diff)
                    }
                    prevIndexInWindow = i
                    winValidMs += cur
                    winClockOffsetMs += cur
                } else {
                    // 原始零值或伪影剔除点：彻底打断相邻配对链；零值持续时间未知，永久失信本包剩余窗口时间轴
                    winRejected += 1
                    prevIndexInWindow = nil
                    if let rawMs = slots[i], rawMs > 0 {
                        winClockOffsetMs += rawMs
                    } else {
                        packetClockTrusted = false
                        winClockTrusted = false
                    }
                }
            }
            flushWindow()
        }

        guard !windows.isEmpty, totalValidBeats >= 30, totalAdjacentPairs >= 20 else {
            return .unavailable(reason: "有效 RR 间期不足 (\(totalValidBeats) 搏 / 剔除 \(totalRejectedBeats) 搏)，未输出 HRV")
        }

        let fullWindows = windows.filter(\.isFullFiveMinWindow)
        let summarySource = fullWindows.isEmpty ? windows : fullWindows
        let medianWinSDNN = (median(summarySource.map(\.sdnnMs)) * 10.0).rounded() / 10.0
        let medianWinRMSSD = (median(summarySource.map(\.rmssdMs)) * 10.0).rounded() / 10.0

        // R1 (P0-2) 彻底闭环：在同一合格窗口上同时校验时间轴可信、有效搏数、时长、伪影率与单窗 SDNN 范围，
        // 写入 HealthKit 的数值 `healthKitSDNNMs` 严格取自该单一窗口的 `sdnnMs`，保证 value + start + end 同源！
        let hkQualifiedWindows = windows.filter {
            $0.isClockTrusted
                && $0.validBeatCount >= 60
                && $0.adjacentPairCount >= 40
                && $0.durationSeconds >= 120.0
                && $0.artifactRatio <= 0.25
                && $0.sdnnMs >= 5.0
                && $0.sdnnMs <= 300.0
        }
        let bestHKWindow = hkQualifiedWindows.max { lhs, rhs in
            if lhs.isFullFiveMinWindow != rhs.isFullFiveMinWindow { return !lhs.isFullFiveMinWindow && rhs.isFullFiveMinWindow }
            return lhs.validBeatCount < rhs.validBeatCount
        }
        let hkEligible = !isFromTruncatedFile && bestHKWindow != nil
        let hkSingleWindowSDNN = hkEligible ? bestHKWindow?.sdnnMs : nil

        let windowLabel = fullWindows.isEmpty
            ? "短窗汇总(\(windows.count)个)"
            : "5分钟完整窗(\(fullWindows.count)/\(windows.count)个)"
        let hkTag = hkEligible ? " · 单合格窗可写健康" : " · 仅应用内参考"

        return HRVAnalysis(
            isAvailable: true,
            sdnnMs: medianWinSDNN,
            healthKitSDNNMs: hkSingleWindowSDNN,
            rmssdMs: medianWinRMSSD,
            validBeatCount: totalValidBeats,
            rejectedBeatCount: totalRejectedBeats,
            adjacentPairCount: totalAdjacentPairs,
            fullFiveMinWindowCount: fullWindows.count,
            windows: windows,
            isHealthKitEligible: hkEligible,
            representativeWindowStart: hkEligible ? bestHKWindow.map { Date(timeIntervalSince1970: $0.startTimestamp) } : nil,
            representativeWindowEnd: hkEligible ? bestHKWindow.map { Date(timeIntervalSince1970: $0.endTimestamp) } : nil,
            sourceFileIDHex: sourceFileIDHex,
            note: "基于\(windowLabel)实测 RR（\(totalValidBeats) 搏，窗口中位数估计\(hkTag)）"
        )
    }

    // MARK: - 3. Sleep Boundary Fusion & Experimental Refinement

    enum FusionConfidence: String, Codable, Equatable, Sendable {
        case high = "高置信"
        case medium = "中置信"
        case low = "低置信(实验性)"
    }

    struct SleepFusionResult: Equatable, Sendable {
        let bedTime: Date
        let wakeTime: Date
        let originalSegments: [SleepSegment]
        let refinedSegments: [SleepSegment]
        let isUnstagedOnly: Bool
        let isBedWindowOnly: Bool
        let unstagedAsleepMinutes: Int?
        let unstagedIntervals: [UnstagedSleepInterval]
        let isExperimentalAdjusted: Bool
        let experimentalAdjustmentNote: String?
        let isFromPartialFile: Bool
        let isNap: Bool
        let stableSessionKey: String
        let sourceFileIDHex: String?
        let originalStats: SleepOriginalStats?
        let confidence: FusionConfidence
        let note: String
        let oxygen: OxygenAnalysis
        let hrv: HRVAnalysis
        let respiratorySamples: [SleepRespSample]
        let heartRateSamples: [TimedU8Sample]
        /// 无原厂分期时由 GlacierWatch 手机端估算的分期（严格隔离：不进入 originalSegments、不写入 Apple 健康）
        var estimatedStages: GlacierSleepStager.Estimate? = nil
    }

    static func fuseSleep(
        sleepDetails: ParsedSleepDetails?,
        sleepStages: ParsedSleepStages?,
        dailyMinutes: [ParsedDailyMinuteRecord],
        stageMapping: SleepStageEnumMapping
    ) -> SleepFusionResult? {
        // P1-12 修复：仅当 SleepDetails 与 SleepStages 属于同一晚睡眠（区间重叠或入睡时间接近）时才配对融合，绝不跨夜拼装！
        let pairedDetails: ParsedSleepDetails?
        let pairedStages: ParsedSleepStages?

        if let sd = sleepDetails, let st = sleepStages, !st.isEmptyNoData {
            if areSameSleepSession(
                bedA: TimeInterval(sd.bedTime), wakeA: TimeInterval(sd.wakeupTime),
                bedB: TimeInterval(st.bedTime), wakeB: TimeInterval(st.wakeupTime)
            ) {
                pairedDetails = sd
                pairedStages = st
            } else if st.wakeupTime > sd.wakeupTime {
                pairedDetails = nil
                pairedStages = st
            } else {
                pairedDetails = sd
                pairedStages = nil
            }
        } else {
            pairedDetails = sleepDetails
            pairedStages = (sleepStages?.isEmptyNoData == false) ? sleepStages : nil
        }

        var originalSegments: [SleepSegment] = []
        var eventUnstagedIntervals: [UnstagedSleepInterval] = []
        var rawBedTS: TimeInterval = 0
        var rawWakeTS: TimeInterval = 0
        var hrSamples: [TimedU8Sample] = []
        var spo2Samples: [TimedU8Sample] = []
        var respSamples: [SleepRespSample] = []
        var rrPackets: [SleepRRPacket] = []
        var sourceFileIDHex: String? = nil
        var isFromPartialFile = false

        if let sd = pairedDetails {
            rawBedTS = TimeInterval(sd.bedTime)
            rawWakeTS = TimeInterval(sd.wakeupTime)
            hrSamples = sd.hrSamples
            spo2Samples = sd.spo2Samples
            respSamples = sd.respiratorySamples
            rrPackets = sd.rrPackets
            sourceFileIDHex = sd.fileID.hexString
            isFromPartialFile = isFromPartialFile || sd.isPartiallyTruncated

            if !sd.stageSpans.isEmpty {
                originalSegments = sd.stageSpans.compactMap { span -> SleepSegment? in
                    guard span.end > span.start,
                          let kind = mapSpanToStageKind(span, mapping: stageMapping) else { return nil }
                    return SleepSegment(
                        stage: kind,
                        start: Date(timeIntervalSince1970: span.start),
                        end: Date(timeIntervalSince1970: span.end)
                    )
                }
            } else if !sd.fallAsleepEvents.isEmpty && !sd.wakeUpEvents.isEmpty {
                // R5 修复：仅有入睡/醒来事件时只生成多个未分期区间，绝不捏造 `.core` 浅睡分期！
                eventUnstagedIntervals = buildUnstagedIntervalsFromEvents(
                    falls: sd.fallAsleepEvents.sorted(),
                    wakes: sd.wakeUpEvents.sorted()
                )
            }
        }

        if originalSegments.isEmpty, let st = pairedStages {
            if rawBedTS == 0 { rawBedTS = TimeInterval(st.bedTime) }
            if rawWakeTS == 0 { rawWakeTS = TimeInterval(st.wakeupTime) }
            if sourceFileIDHex == nil { sourceFileIDHex = st.fileID.hexString }
            isFromPartialFile = isFromPartialFile || st.isPartiallyTruncated
            originalSegments = st.stageSpans.compactMap { span -> SleepSegment? in
                guard span.end > span.start,
                      let kind = mapSpanToStageKind(span, mapping: stageMapping) else { return nil }
                return SleepSegment(
                    stage: kind,
                    start: Date(timeIntervalSince1970: span.start),
                    end: Date(timeIntervalSince1970: span.end)
                )
            }
        }

        // 标准化为严格单调、无重叠的睡眠分期时间线
        originalSegments = normalizeNonOverlappingSegments(originalSegments)

        // 记录手表原厂原始统计（供默认忠实展示及与实验性裁剪对照）
        let originalStats: SleepOriginalStats? = {
            if let st = pairedStages, !st.isEmptyNoData {
                let stageSum = st.deepMinutes + st.lightMinutes + st.remMinutes
                let totalAsleep = st.sleepDurationMin > 0 ? st.sleepDurationMin : (stageSum > 0 ? stageSum : nil)
                return SleepOriginalStats(
                    bedTime: Date(timeIntervalSince1970: TimeInterval(st.bedTime)),
                    wakeTime: Date(timeIntervalSince1970: TimeInterval(st.wakeupTime)),
                    totalAsleepMinutes: totalAsleep,
                    deepMinutes: st.deepMinutes > 0 ? st.deepMinutes : nil,
                    coreMinutes: st.lightMinutes > 0 ? st.lightMinutes : nil,
                    remMinutes: st.remMinutes > 0 ? st.remMinutes : nil,
                    awakeMinutes: st.wakeMinutes > 0 ? st.wakeMinutes : nil,
                    sourceLabel: "手表原厂 SleepStages v\(st.fileID.version)"
                )
            }
            if let sd = pairedDetails, let sum = sd.latestSummary {
                let stageSum = sum.deepDurationMin + sum.lightDurationMin + sum.remDurationMin
                let totalAsleep = sum.sleepDurationMin > 0 ? sum.sleepDurationMin : (stageSum > 0 ? stageSum : nil)
                return SleepOriginalStats(
                    bedTime: Date(timeIntervalSince1970: TimeInterval(sd.bedTime)),
                    wakeTime: Date(timeIntervalSince1970: TimeInterval(sd.wakeupTime)),
                    totalAsleepMinutes: totalAsleep,
                    deepMinutes: sum.deepDurationMin > 0 ? sum.deepDurationMin : nil,
                    coreMinutes: sum.lightDurationMin > 0 ? sum.lightDurationMin : nil,
                    remMinutes: sum.remDurationMin > 0 ? sum.remDurationMin : nil,
                    awakeMinutes: sum.wakeDurationMin > 0 ? sum.wakeDurationMin : nil,
                    sourceLabel: "手表原厂 Type16 汇总"
                )
            }
            if !originalSegments.isEmpty, let first = originalSegments.first, let maxEnd = originalSegments.map(\.end).max() {
                let deep = originalSegments.filter { $0.stage == .deep }.reduce(0) { $0 + $1.durationMinutes }
                let core = originalSegments.filter { $0.stage == .core }.reduce(0) { $0 + $1.durationMinutes }
                let rem = originalSegments.filter { $0.stage == .rem }.reduce(0) { $0 + $1.durationMinutes }
                let awake = originalSegments.filter { $0.stage == .awake }.reduce(0) { $0 + $1.durationMinutes }
                return SleepOriginalStats(
                    bedTime: first.start,
                    wakeTime: maxEnd,
                    totalAsleepMinutes: deep + core + rem,
                    deepMinutes: deep,
                    coreMinutes: core,
                    remMinutes: rem,
                    awakeMinutes: awake,
                    sourceLabel: "手表原厂分期"
                )
            }
            return nil
        }()

        let isUnstagedOnly = originalSegments.isEmpty
        var isBedWindowOnly = false
        var finalUnstagedIntervals: [UnstagedSleepInterval] = []
        var unstagedMins: Int? = nil

        if isUnstagedOnly {
            if !eventUnstagedIntervals.isEmpty {
                finalUnstagedIntervals = eventUnstagedIntervals
                unstagedMins = finalUnstagedIntervals.reduce(0) { $0 + $1.durationMinutes }
            } else if let factoryAsleep = originalStats?.totalAsleepMinutes, factoryAsleep > 0, rawBedTS > 0, rawWakeTS > rawBedTS {
                // P0-3 修复：总时长与区间证据严格分离！仅有原厂总时长时保留 unstagedMins 展示，绝不将整个 [bedTime, wakeTime] 扩充为已睡区间！
                finalUnstagedIntervals = []
                unstagedMins = factoryAsleep
            } else if rawBedTS > 0, rawWakeTS > rawBedTS {
                // P0-06 修复：仅含头部就寝/起床窗口而无分期、无事件、无原厂已睡时长时，严格标记为就寝窗口，绝不宣称为 100% 已睡！
                isBedWindowOnly = true
                finalUnstagedIntervals = []
                unstagedMins = nil
            } else {
                return nil
            }
        }

        let origBed: Date
        let origWake: Date
        if let first = originalSegments.first, let maxEnd = originalSegments.map(\.end).max() {
            origBed = first.start
            origWake = maxEnd
        } else if let first = finalUnstagedIntervals.first, let maxEnd = finalUnstagedIntervals.map(\.end).max() {
            origBed = first.start
            origWake = maxEnd
        } else {
            origBed = Date(timeIntervalSince1970: rawBedTS)
            origWake = Date(timeIntervalSince1970: rawWakeTS)
        }

        let nightWindowStart = origBed.timeIntervalSince1970 - 1800
        let nightWindowEnd = origWake.timeIntervalSince1970 + 1800
        let nightMinutes = dailyMinutes.filter {
            let t = TimeInterval($0.timestamp)
            return t >= nightWindowStart && t <= nightWindowEnd
        }

        if spo2Samples.isEmpty {
            spo2Samples = nightMinutes.compactMap { rec in
                guard let v = rec.spo2 else { return nil }
                return TimedU8Sample(timestamp: TimeInterval(rec.timestamp), value: v)
            }
        }
        if hrSamples.isEmpty {
            hrSamples = nightMinutes.compactMap { rec in
                guard let v = rec.heartRate else { return nil }
                return TimedU8Sample(timestamp: TimeInterval(rec.timestamp), value: v)
            }
        }

        // 实验性边界校对：仅作为可选对照存入 `refinedSegments`，默认展示严格保留手表原厂 `originalSegments`！
        var refinedSegments = originalSegments
        var trimmedStartMin = 0
        var trimmedEndMin = 0

        if !nightMinutes.isEmpty && refinedSegments.count >= 2 {
            while refinedSegments.count >= 2 {
                let first = refinedSegments[0]
                guard first.stage == .awake || (first.stage == .core && first.durationMinutes <= 15) else { break }
                let overlapWalk = nightMinutes.contains { rec in
                    let t = TimeInterval(rec.timestamp)
                    return t >= first.start.timeIntervalSince1970
                        && t < first.end.timeIntervalSince1970
                        && (rec.steps ?? 0) >= 20
                }
                if overlapWalk {
                    trimmedStartMin += first.durationMinutes
                    refinedSegments.removeFirst()
                } else {
                    break
                }
            }

            while refinedSegments.count >= 2 {
                let last = refinedSegments[refinedSegments.count - 1]
                guard last.stage == .awake || (last.stage == .core && last.durationMinutes <= 15) else { break }
                let overlapWalk = nightMinutes.contains { rec in
                    let t = TimeInterval(rec.timestamp)
                    return t >= last.start.timeIntervalSince1970
                        && t < last.end.timeIntervalSince1970
                        && (rec.steps ?? 0) >= 20
                }
                if overlapWalk {
                    trimmedEndMin += last.durationMinutes
                    refinedSegments.removeLast()
                } else {
                    break
                }
            }
        }

        let oxygen = analyzeOxygen(samples: spo2Samples, minuteActivity: nightMinutes)
        let hrv = analyzeHRV(
            rrPackets: rrPackets,
            sourceFileIDHex: sourceFileIDHex,
            isFromTruncatedFile: isFromPartialFile
        )

        let sleepSpanMin = max(1, Int((origWake.timeIntervalSince(origBed) / 60.0).rounded()))
        let wasAdjusted = (trimmedStartMin > 0 || trimmedEndMin > 0)
        let hasMultiStage = Set(originalSegments.map(\.stage)).count >= 3
        let hrCoverageRatio = sleepSpanMin > 0 ? min(1.0, Double(hrSamples.count) / Double(max(1, sleepSpanMin / 5))) : 0.0

        // 区分白天午睡/零星小睡与夜间主睡眠：白天 <3 小时小睡绝不顶掉昨晚主睡眠
        let asleepForNapCheck: Int = {
            if !originalSegments.isEmpty {
                return originalSegments.filter { $0.stage != .awake }.reduce(0) { $0 + $1.durationMinutes }
            }
            if let f = originalStats?.totalAsleepMinutes, f > 0 { return f }
            return unstagedMins ?? sleepSpanMin
        }()
        let cal = Calendar.current
        let bedHour = cal.component(.hour, from: origBed)
        let wakeHour = cal.component(.hour, from: origWake)
        let spansNocturnalWindow = (bedHour >= 20 || bedHour < 6)
            || (wakeHour >= 22 || wakeHour < 10)
            || !cal.isDate(origBed, inSameDayAs: origWake)
        let isNap = asleepForNapCheck < 180 && !spansNocturnalWindow

        let bedBucket = Int((origBed.timeIntervalSince1970 / 900.0).rounded())
        let wakeBucket = Int((origWake.timeIntervalSince1970 / 900.0).rounded())
        let stableSessionKey = "watch_\(isNap ? "nap" : "main")_\(bedBucket)_\(wakeBucket)"

        // 严谨置信度分级：部分截断/无分期/仅就寝窗口必为低置信；高置信需多期+完整文件+充足心率覆盖
        let confidence: FusionConfidence = {
            if isUnstagedOnly || isBedWindowOnly || isFromPartialFile || !hasMultiStage {
                return .low
            }
            if hrCoverageRatio >= 0.60 || hrv.isAvailable {
                return .high
            }
            return .medium
        }()

        let experimentalNote: String? = wasAdjusted
            ? "实验性边界参考：依据同步步数识别入睡前 \(trimmedStartMin)m / 起床后 \(trimmedEndMin)m 活动，默认仍忠实展示手表原厂分期"
            : nil

        let note: String
        if isBedWindowOnly {
            note = "低置信度：原始睡眠文件仅含就寝/起床窗口，不含分期与已睡时长（已按就寝窗口展示，不写入 Apple 健康）"
        } else if isUnstagedOnly && finalUnstagedIntervals.isEmpty {
            note = "低置信度：手表原厂仅提供睡眠总时长（未附带起止分段），已忠实展示原厂总时长，不虚构区间写入 Apple 健康"
        } else if isUnstagedOnly {
            note = "低置信度：原始文件仅含入睡/起床事件（\(finalUnstagedIntervals.count) 段未分期区间，绝不捏造浅睡分期）"
        } else if isFromPartialFile {
            note = "低置信度：原始睡眠文件存在截断或块回滚（仅展示已恢复原厂分期）"
        } else if !hasMultiStage {
            note = "低置信度：手表原始文件分期类型不足 3 种"
        } else if wasAdjusted {
            note = "忠实展示 K65 原厂分期（另提供实验性步数边界裁剪对照）"
        } else {
            note = "睡眠分期核验：K65 原厂分期完整且与同步活动度一致"
        }

        // K65 固件四分期依赖小米运动健康回写；无原厂分期时在手机端估算，结果单独存放并明确标注
        let estimatedStages: GlacierSleepStager.Estimate? = (isUnstagedOnly && !isBedWindowOnly)
            ? GlacierSleepStager.estimate(
                bedTime: origBed,
                wakeTime: origWake,
                sleepIntervals: finalUnstagedIntervals,
                heartRateSamples: hrSamples,
                rrPackets: rrPackets,
                minuteRecords: nightMinutes
            )
            : nil

        return SleepFusionResult(
            bedTime: origBed,
            wakeTime: origWake,
            originalSegments: originalSegments,
            refinedSegments: refinedSegments,
            isUnstagedOnly: isUnstagedOnly,
            isBedWindowOnly: isBedWindowOnly,
            unstagedAsleepMinutes: unstagedMins,
            unstagedIntervals: finalUnstagedIntervals,
            isExperimentalAdjusted: wasAdjusted,
            experimentalAdjustmentNote: experimentalNote,
            isFromPartialFile: isFromPartialFile,
            isNap: isNap,
            stableSessionKey: stableSessionKey,
            sourceFileIDHex: sourceFileIDHex,
            originalStats: originalStats,
            confidence: confidence,
            note: note,
            oxygen: oxygen,
            hrv: hrv,
            respiratorySamples: respSamples,
            heartRateSamples: hrSamples,
            estimatedStages: estimatedStages
        )
    }

    // MARK: - 4. Archive Batch Processing & Dashboard Mapping (Background-Safe Pure Function)

    struct RefinedWatchReport: Equatable, Sendable {
        let sleepFusion: SleepFusionResult?
        let sleepSessionCount: Int
        let hasAnySleepFiles: Bool
        let unsupportedSleepVersions: [String]
        let unsupportedActivityLabels: [String]
        let corruptedFileDetails: [String]
        let oxygen: OxygenAnalysis
        let hrv: HRVAnalysis
        let latestDailySummary: ParsedDailySummary?
        let latestSummaryIsToday: Bool
        let totalMinuteRecords: Int
        let parsedFileCount: Int
        let partialFileCount: Int
        let unsupportedFileCount: Int
        let corruptedFileCount: Int
        let updatedAt: Date

        var badgeSummary: String {
            var parts: [String] = []
            if let spo2 = oxygen.filteredAverage {
                parts.append("血氧均值 \(spo2)%")
            }
            if hrv.isAvailable, let sdnn = hrv.sdnnMs, let rmssd = hrv.rmssdMs {
                parts.append(String(format: "HRV SDNN %.0f / RMSSD %.0f ms", sdnn, rmssd))
            }
            if sleepSessionCount > 0, let sleep = sleepFusion {
                parts.append("睡眠 \(sleepSessionCount)段(\(sleep.confidence.rawValue))")
            } else if !unsupportedSleepVersions.isEmpty {
                parts.append("睡眠待适配(\(unsupportedSleepVersions.joined(separator: ",")))")
            }
            return parts.isEmpty ? "已归档 \(parsedFileCount) 份原始文件" : parts.joined(separator: " · ")
        }
    }

    struct DailySnapshotPatch: Equatable, Sendable {
        var dayKey: String = ""
        var todaySteps: Int?
        var stepsMeasuredAt: Date?
        var activeCalories: Int?
        var caloriesMeasuredAt: Date?
        var distanceMeters: Int?
        var distanceMeasuredAt: Date?
        var standHours: Int?
        var standHoursMeasuredAt: Date?
        var restingHeartRate: Int?
        var currentHeartRate: Int?
        var currentHeartRateMeasuredAt: Date?
        var heartRateHistory: [Int]?
        var timedHeartRatePoints: [TimedHeartRatePoint]?
        var latestSpO2: Int?
        var latestSpO2MeasuredAt: Date?
        var minSpO2: Int?
        var maxSpO2: Int?
        var spo2History: [Int]?
        var averageStress: Int?
        var stressBuckets: [RangeBucket]?
        var hrvSDNNMs: Double?
        var hrvHealthKitSDNNMs: Double?
        var hrvRMSSDMs: Double?
        var hrvIsFromRealRR: Bool = false
        var hrvIsHealthKitEligible: Bool = false
        var hrvWindowStart: Date?
        var hrvWindowEnd: Date?
        var hrvSourceFileIDHex: String?
        /// 纯手表 28 天本地归档聚合基线与负荷（不依赖 Apple 健康回读）
        var watchDaily7Loads: [Double]?
        var watchChronic28Load: Double?
        var watchBaselineRestingHR: Double?
        var watchBaselineHRVMs: Double?
        /// 标记本次补丁中至少有一项来自真实手表今日或最新睡眠数据
        var hasAnyRealMetric: Bool {
            todaySteps != nil || activeCalories != nil || distanceMeters != nil || standHours != nil
                || restingHeartRate != nil || currentHeartRate != nil
                || latestSpO2 != nil || averageStress != nil || hrvIsFromRealRR
        }
    }

    struct ArchiveProcessingOutput: Sendable {
        let report: RefinedWatchReport
        let sleepNight: SleepNightSummary?
        let sleepNights: [SleepNightSummary]
        let dailyPatch: DailySnapshotPatch
        let diagnosticUpdates: [String: RawHealthArchive.ParseDiagnostic]
    }

    /// 纯值后台处理入口：不访问 `RawHealthArchive` 实例或主线程状态，返回批量诊断更新供主线程一次落盘
    static func processArchiveSnapshot(
        _ items: [RawHealthArchive.ProcessingItem],
        stageMapping: SleepStageEnumMapping,
        now: Date = Date()
    ) -> ArchiveProcessingOutput {
        var dailyMinutes: [ParsedDailyMinuteRecord] = []
        var allDailySummaries: [ParsedDailySummary] = []
        var latestSummary: ParsedDailySummary? = nil
        var todaySummary: ParsedDailySummary? = nil
        var sleepDetailsList: [ParsedSleepDetails] = []
        var sleepStagesList: [ParsedSleepStages] = []
        var manualDedup: [String: ParsedManualSample] = [:]
        var diagnostics: [String: RawHealthArchive.ParseDiagnostic] = [:]
        var unsupportedSleepVersionSet: Set<String> = []
        var unsupportedActivityLabelSet: Set<String> = []
        var corruptedDetailsList: [String] = []

        var parsedCount = 0
        var partialCount = 0
        var unsupportedCount = 0
        var corruptedCount = 0

        // R11 修复：统一使用手机本地日历的完整 [dayStart, nextDayStart) 区间并排除未来异常时间戳（Summary/Minutes/Manual 全口径一致）
        let cal = Calendar.current
        let dayStartDate = cal.startOfDay(for: now)
        let nextDayDate = cal.date(byAdding: .day, value: 1, to: dayStartDate) ?? dayStartDate.addingTimeInterval(86400)
        let todayStart = UInt32(max(0, dayStartDate.timeIntervalSince1970))
        let nextDayStart = UInt32(max(0, nextDayDate.timeIntervalSince1970))
        let futureCap = UInt32(max(0, now.timeIntervalSince1970 + 300))

        // 按最近核验时间升序处理，确保同分钟多文件合并时较新快照字段优先，且不会用 nil 覆盖旧非空字段
        let orderedItems = items.sorted { $0.entry.lastVerifiedAt < $1.entry.lastVerifiedAt }

        for item in orderedItems {
            if Task.isCancelled { break }
            let entry = item.entry
            let res = XiaomiActivityParsers.parse(rawData: item.rawData)
            switch res {
            case .success(let parsed):
                if item.isLatestForFileID { parsedCount += 1 }
                let kind: RawHealthArchive.ParseStatusKind = {
                    if case .empty = parsed { return .empty }
                    return .success
                }()
                diagnostics[entry.id] = .init(status: kind, summary: parsed.shortSummary, errorOffset: nil, updatedAt: now)
                ingestParsedFile(
                    parsed,
                    isLatestForFileID: item.isLatestForFileID,
                    todayStart: todayStart,
                    nextDayStart: nextDayStart,
                    futureCap: futureCap,
                    dailyMinutes: &dailyMinutes,
                    allDailySummaries: &allDailySummaries,
                    latestSummary: &latestSummary,
                    todaySummary: &todaySummary,
                    sleepDetailsList: &sleepDetailsList,
                    sleepStagesList: &sleepStagesList,
                    manualDedup: &manualDedup
                )

            case .partial(let parsed, let offset, let reason):
                if item.isLatestForFileID { partialCount += 1 }
                diagnostics[entry.id] = .init(status: .partial, summary: reason, errorOffset: offset, updatedAt: now)
                ingestParsedFile(
                    parsed,
                    isLatestForFileID: item.isLatestForFileID,
                    todayStart: todayStart,
                    nextDayStart: nextDayStart,
                    futureCap: futureCap,
                    dailyMinutes: &dailyMinutes,
                    allDailySummaries: &allDailySummaries,
                    latestSummary: &latestSummary,
                    todaySummary: &todaySummary,
                    sleepDetailsList: &sleepDetailsList,
                    sleepStagesList: &sleepStagesList,
                    manualDedup: &manualDedup
                )

            case .unsupportedVersion(let fileID, let detail):
                if item.isLatestForFileID {
                    unsupportedCount += 1
                    if fileID.isSleepDetails || fileID.isSleepStages || (fileID.category == .activity && fileID.subtype == WatchFileID.ActivitySubtype.sleepStages) {
                        let tag = fileID.isSleepDetails
                            ? "SleepDetails v\(fileID.version)"
                            : "SleepStages(\(fileID.detailType.label)) v\(fileID.version)"
                        unsupportedSleepVersionSet.insert(tag)
                    }
                    if fileID.category == .activity {
                        unsupportedActivityLabelSet.insert(fileID.humanLabel)
                    }
                }
                diagnostics[entry.id] = .init(status: .unsupportedVersion, summary: detail, errorOffset: nil, updatedAt: now)

            case .corrupted(let fileID, let offset, let reason):
                if item.isLatestForFileID {
                    corruptedCount += 1
                    let label = fileID?.humanLabel ?? entry.fileIDHex
                    corruptedDetailsList.append("\(label)：\(reason)")
                }
                diagnostics[entry.id] = .init(status: .corrupted, summary: reason, errorOffset: offset, updatedAt: now)
            }
        }

        // P1-14 修复：同时间戳分钟记录逐字段合并，绝不让后到达记录的 nil 覆写已有心率/血氧/压力/距离！
        var minuteByTS: [UInt32: ParsedDailyMinuteRecord] = [:]
        for rec in dailyMinutes {
            if let prev = minuteByTS[rec.timestamp] {
                minuteByTS[rec.timestamp] = mergeMinuteRecord(prev, with: rec)
            } else {
                minuteByTS[rec.timestamp] = rec
            }
        }
        let mergedMinutes = minuteByTS.values.sorted { $0.timestamp < $1.timestamp }
        let manualSamples = manualDedup.values.sorted { $0.timestamp < $1.timestamp }

        // P0-06 + P1-12 修复：完整保留归档内所有夜晚睡眠与白天小睡，主睡眠优先（白天小睡绝不顶掉昨晚主睡眠）
        let allFusions = buildAllSleepFusions(
            sleepDetailsList: sleepDetailsList,
            sleepStagesList: sleepStagesList,
            dailyMinutes: mergedMinutes,
            stageMapping: stageMapping
        )
        let primarySleepFusion = allFusions.first(where: { !$0.isNap }) ?? allFusions.first
        let allSleepNights = allFusions.map { buildSleepNightSummary(from: $0, allFusions: allFusions, now: now) }
        let primaryNightSummary = allSleepNights.first(where: { !$0.isNap }) ?? allSleepNights.first

        let todayMinutes = mergedMinutes.filter { $0.timestamp >= todayStart && $0.timestamp < nextDayStart && $0.timestamp <= futureCap }

        var todaySpO2Inputs: [TimedU8Sample] = todayMinutes.compactMap { rec in
            guard let v = rec.spo2 else { return nil }
            return TimedU8Sample(timestamp: TimeInterval(rec.timestamp), value: v)
        }
        for m in manualSamples where m.kind == .spo2 && m.timestamp >= todayStart && m.timestamp < nextDayStart && m.timestamp <= futureCap {
            todaySpO2Inputs.append(TimedU8Sample(timestamp: TimeInterval(m.timestamp), value: Int(m.value.rounded())))
        }
        let todayOxygen = analyzeOxygen(samples: todaySpO2Inputs, minuteActivity: todayMinutes)

        // P1-15 修复：按最新有效采样时间戳比较今日血氧与近期（<=36h）睡眠血氧，绝不让数日前旧睡眠血氧覆写今日读数！
        let todayLatestSpO2TS = todayOxygen.samples.last(where: { $0.quality != .outOfRange })?.timestamp
        let sleepLatestSpO2TS: TimeInterval? = {
            guard let sf = primarySleepFusion, sf.oxygen.hasValidData,
                  let ts = sf.oxygen.samples.last(where: { $0.quality != .outOfRange })?.timestamp,
                  (now.timeIntervalSince1970 - ts) <= 36 * 3600 else {
                return nil
            }
            return ts
        }()

        let combinedOxygen: OxygenAnalysis
        let latestSpO2MeasuredAt: Date?
        if let sleepTS = sleepLatestSpO2TS, let sf = primarySleepFusion,
           todayLatestSpO2TS == nil || sleepTS > todayLatestSpO2TS! {
            combinedOxygen = sf.oxygen
            latestSpO2MeasuredAt = Date(timeIntervalSince1970: sleepTS)
        } else if todayOxygen.hasValidData {
            combinedOxygen = todayOxygen
            latestSpO2MeasuredAt = todayLatestSpO2TS.map { Date(timeIntervalSince1970: $0) }
        } else {
            combinedOxygen = todayOxygen
            latestSpO2MeasuredAt = nil
        }

        let combinedHRV = primarySleepFusion?.hrv ?? .unavailable(reason: "尚未采集到包含 Type 1 RR 间期的原始睡眠文件")
        var patch = buildDailyPatch(
            dayKey: DailyHealthSnapshot.makeDayKey(now),
            todaySummary: todaySummary,
            todayMinutes: todayMinutes,
            manuals: manualSamples,
            todayStart: todayStart,
            nextDayStart: nextDayStart,
            futureCap: futureCap,
            oxygen: combinedOxygen,
            latestSpO2MeasuredAt: latestSpO2MeasuredAt,
            hrv: combinedHRV
        )

        // 纯手表 28 天本地历史基线与 7/28 日负荷聚合（完全基于本地 RawHealthArchive，不回读 Apple 健康！）
        let watchBaselines = computeWatch28DayBaselines(
            allDailySummaries: allDailySummaries,
            allMinutes: mergedMinutes,
            allSleepFusions: allFusions,
            dayStartDate: dayStartDate,
            futureCap: futureCap
        )
        patch.watchDaily7Loads = watchBaselines.daily7Loads
        patch.watchChronic28Load = watchBaselines.chronic28Load
        patch.watchBaselineRestingHR = watchBaselines.baselineRestingHR
        patch.watchBaselineHRVMs = watchBaselines.baselineHRVMs

        let unsupportedSleepVersions = unsupportedSleepVersionSet.sorted()
        let unsupportedActivityLabels = unsupportedActivityLabelSet.sorted()
        let hasAnySleepFiles = !sleepDetailsList.isEmpty || !sleepStagesList.isEmpty || !unsupportedSleepVersions.isEmpty

        let report = RefinedWatchReport(
            sleepFusion: primarySleepFusion,
            sleepSessionCount: allSleepNights.count,
            hasAnySleepFiles: hasAnySleepFiles,
            unsupportedSleepVersions: unsupportedSleepVersions,
            unsupportedActivityLabels: unsupportedActivityLabels,
            corruptedFileDetails: corruptedDetailsList,
            oxygen: combinedOxygen,
            hrv: combinedHRV,
            latestDailySummary: todaySummary ?? latestSummary,
            latestSummaryIsToday: todaySummary != nil,
            totalMinuteRecords: mergedMinutes.count,
            parsedFileCount: parsedCount,
            partialFileCount: partialCount,
            unsupportedFileCount: unsupportedCount,
            corruptedFileCount: corruptedCount,
            updatedAt: now
        )
        return ArchiveProcessingOutput(
            report: report,
            sleepNight: primaryNightSummary,
            sleepNights: allSleepNights,
            dailyPatch: patch,
            diagnosticUpdates: diagnostics
        )
    }

    private static func ingestParsedFile(
        _ parsed: ParsedActivityFile,
        isLatestForFileID: Bool,
        todayStart: UInt32,
        nextDayStart: UInt32,
        futureCap: UInt32,
        dailyMinutes: inout [ParsedDailyMinuteRecord],
        allDailySummaries: inout [ParsedDailySummary],
        latestSummary: inout ParsedDailySummary?,
        todaySummary: inout ParsedDailySummary?,
        sleepDetailsList: inout [ParsedSleepDetails],
        sleepStagesList: inout [ParsedSleepStages],
        manualDedup: inout [String: ParsedManualSample]
    ) {
        switch parsed {
        case .empty:
            break
        case .dailyDetails(let d):
            guard isLatestForFileID else { return }
            dailyMinutes.append(contentsOf: d.records)
        case .dailySummary(let s):
            guard isLatestForFileID else { return }
            allDailySummaries.append(s)
            if let cur = latestSummary {
                if s.fileID.timestamp >= cur.fileID.timestamp { latestSummary = s }
            } else {
                latestSummary = s
            }
            // R11 修复：Summary 与分钟/手动测量共用同一 [todayStart, nextDayStart) 与未来上限 futureCap！
            let ts = s.fileID.timestamp
            if ts >= todayStart && ts < nextDayStart && ts <= futureCap {
                if let cur = todaySummary {
                    if s.fileID.timestamp >= cur.fileID.timestamp { todaySummary = s }
                } else {
                    todaySummary = s
                }
            }
        case .sleepDetails(let sd):
            guard isLatestForFileID else { return }
            sleepDetailsList.append(sd)
        case .sleepStages(let st):
            guard isLatestForFileID else { return }
            sleepStagesList.append(st)
        case .manualSamples(let ms):
            // 对齐 ACTIVITY.md §6.5：跨所有历史快照累积并按 (timestamp, kind) 去重，不丢弃早先同步的手动测量
            for sample in ms.samples {
                let key = "\(sample.timestamp)_\(sample.kind.rawValue)"
                manualDedup[key] = sample
            }
        }
    }

    /// 严格按“今日”范围 `[todayStart, nextDayStart)` 构建 DailySnapshotPatch：绝不拿昨日摘要或历史/未来记录覆写今日体征
    private static func buildDailyPatch(
        dayKey: String,
        todaySummary: ParsedDailySummary?,
        todayMinutes: [ParsedDailyMinuteRecord],
        manuals: [ParsedManualSample],
        todayStart: UInt32,
        nextDayStart: UInt32,
        futureCap: UInt32,
        oxygen: OxygenAnalysis,
        latestSpO2MeasuredAt: Date?,
        hrv: HRVAnalysis
    ) -> DailySnapshotPatch {
        var patch = DailySnapshotPatch()
        patch.dayKey = dayKey

        // R2-06 修复：各字段严格使用自身真实所属时间戳（绝不借用无关分钟记录时间虚增旧摘要新鲜度！）
        let stepMinuteRecs = todayMinutes.compactMap { r -> (UInt32, Int)? in
            guard let v = r.steps else { return nil }
            return (r.timestamp, v)
        }
        let calMinuteRecs = todayMinutes.compactMap { r -> (UInt32, Int)? in
            guard let v = r.activeCalories else { return nil }
            return (r.timestamp, v)
        }
        let sumMinuteSteps = stepMinuteRecs.reduce(0) { $0 + $1.1 }
        let sumMinuteCals = calMinuteRecs.reduce(0) { $0 + $1.1 }

        if let s = todaySummary {
            let summaryDate = Date(timeIntervalSince1970: TimeInterval(s.fileID.timestamp))
            if let steps = s.steps {
                let summarySteps = Int(steps)
                if !stepMinuteRecs.isEmpty && sumMinuteSteps > summarySteps,
                   let latestMinTS = stepMinuteRecs.last?.0 {
                    patch.todaySteps = sumMinuteSteps
                    patch.stepsMeasuredAt = Date(timeIntervalSince1970: TimeInterval(latestMinTS))
                } else {
                    patch.todaySteps = summarySteps
                    patch.stepsMeasuredAt = summaryDate
                }
            }
            if let kcal = s.activeCalories {
                let summaryCals = Int(kcal)
                if !calMinuteRecs.isEmpty && sumMinuteCals > summaryCals,
                   let latestMinTS = calMinuteRecs.last?.0 {
                    patch.activeCalories = sumMinuteCals
                    patch.caloriesMeasuredAt = Date(timeIntervalSince1970: TimeInterval(latestMinTS))
                } else {
                    patch.activeCalories = summaryCals
                    patch.caloriesMeasuredAt = summaryDate
                }
            }
            if let stand = s.standingHours {
                patch.standHours = stand
                patch.standHoursMeasuredAt = summaryDate
            }
            if let restHR = s.hrResting, restHR >= 35 && restHR <= 120 {
                patch.restingHeartRate = Int(restHR)
            }
        }

        // 允许真实 0 步 / 0 卡 / 0 米（新一天清零后不再被 >0 拦截），并携带各字段真实覆盖时间戳
        if patch.todaySteps == nil, !stepMinuteRecs.isEmpty {
            patch.todaySteps = sumMinuteSteps
            patch.stepsMeasuredAt = stepMinuteRecs.last.map { Date(timeIntervalSince1970: TimeInterval($0.0)) }
        }
        if patch.activeCalories == nil, !calMinuteRecs.isEmpty {
            patch.activeCalories = sumMinuteCals
            patch.caloriesMeasuredAt = calMinuteRecs.last.map { Date(timeIntervalSince1970: TimeInterval($0.0)) }
        }
        let distRecs = todayMinutes.compactMap { r -> (UInt32, Int)? in
            guard let v = r.distanceMeters else { return nil }
            return (r.timestamp, v)
        }
        if !distRecs.isEmpty {
            patch.distanceMeters = distRecs.reduce(0) { $0 + $1.1 }
            patch.distanceMeasuredAt = distRecs.last.map { Date(timeIntervalSince1970: TimeInterval($0.0)) }
        }

        // 仅使用今日分钟心率与今日手动心率测量，记录真实测量时间戳；不回退全历史
        var timedHRs: [(ts: UInt32, hr: Int)] = todayMinutes.compactMap { rec in
            guard let hr = rec.heartRate, (30...230).contains(hr) else { return nil }
            return (rec.timestamp, hr)
        }
        for m in manuals where m.kind == .heartRate && m.timestamp >= todayStart && m.timestamp < nextDayStart && m.timestamp <= futureCap {
            let iv = Int(m.value.rounded())
            if (30...230).contains(iv) {
                timedHRs.append((m.timestamp, iv))
            }
        }
        timedHRs.sort { $0.ts < $1.ts }
        if let latest = timedHRs.last {
            patch.currentHeartRate = latest.hr
            patch.currentHeartRateMeasuredAt = Date(timeIntervalSince1970: TimeInterval(latest.ts))
            let tail = Array(timedHRs.suffix(16))
            patch.heartRateHistory = tail.map(\.hr)
            patch.timedHeartRatePoints = tail.map {
                TimedHeartRatePoint(timestamp: Date(timeIntervalSince1970: TimeInterval($0.ts)), bpm: $0.hr)
            }
        }

        if oxygen.hasValidData {
            patch.latestSpO2 = oxygen.latestFiltered ?? oxygen.filteredAverage
            patch.latestSpO2MeasuredAt = latestSpO2MeasuredAt
            patch.minSpO2 = oxygen.filteredMin
            patch.maxSpO2 = oxygen.filteredMax
            let hist = oxygen.samples
                .filter { $0.quality != .outOfRange }
                .map(\.filteredValue)
            if !hist.isEmpty {
                patch.spo2History = Array(hist.suffix(16))
            }
        } else if let s = todaySummary, let avg = s.spo2Avg, avg >= 50 && avg <= 100 {
            patch.latestSpO2 = Int(avg)
            let summaryTS = max(s.spo2MaxTs ?? 0, s.spo2MinTs ?? 0)
            let ts = summaryTS >= todayStart && summaryTS <= futureCap ? summaryTS : s.fileID.timestamp
            patch.latestSpO2MeasuredAt = Date(timeIntervalSince1970: TimeInterval(ts))
            patch.minSpO2 = s.spo2Min.map(Int.init) ?? Int(avg)
            patch.maxSpO2 = s.spo2Max.map(Int.init) ?? Int(avg)
        }

        var stressVals: [(ts: UInt32, val: Int)] = todayMinutes.compactMap { r in
            guard let st = r.stress, (1...100).contains(st) else { return nil }
            return (r.timestamp, st)
        }
        for m in manuals where m.kind == .stress && m.timestamp >= todayStart && m.timestamp < nextDayStart && m.timestamp <= futureCap {
            let iv = Int(m.value.rounded())
            if (1...100).contains(iv) {
                stressVals.append((m.timestamp, iv))
            }
        }
        if !stressVals.isEmpty {
            let avg = Int((Double(stressVals.map(\.val).reduce(0, +)) / Double(stressVals.count)).rounded())
            patch.averageStress = avg
            patch.stressBuckets = bucketIntoRangeBuckets(stressVals.map { Double($0.val) }, bucketCount: 12)
        } else if let s = todaySummary, let avg = s.stressAvg, avg >= 1 && avg <= 100 {
            patch.averageStress = Int(avg)
        }

        // R1 (P0-2) 修复：应用内展示用多窗中位数 `sdnnMs`，Apple Health 写入严格使用单合格窗同源 `healthKitSDNNMs` + 起止时间
        if hrv.isAvailable, let sdnn = hrv.sdnnMs {
            patch.hrvSDNNMs = sdnn
            patch.hrvHealthKitSDNNMs = hrv.healthKitSDNNMs
            patch.hrvRMSSDMs = hrv.rmssdMs
            patch.hrvIsFromRealRR = true
            patch.hrvIsHealthKitEligible = hrv.isHealthKitEligible && hrv.healthKitSDNNMs != nil
            patch.hrvWindowStart = hrv.representativeWindowStart
            patch.hrvWindowEnd = hrv.representativeWindowEnd
            patch.hrvSourceFileIDHex = hrv.sourceFileIDHex
        } else {
            patch.hrvIsFromRealRR = false
            patch.hrvIsHealthKitEligible = false
        }

        return patch
    }

    /// 纯手表 28 天本地归档聚合：从历史 DailySummary / DailyDetails / Sleep RR 计算 7/28 日负荷与静息心率/HRV 个人基线
    private static func computeWatch28DayBaselines(
        allDailySummaries: [ParsedDailySummary],
        allMinutes: [ParsedDailyMinuteRecord],
        allSleepFusions: [SleepFusionResult],
        dayStartDate: Date,
        futureCap: UInt32
    ) -> (daily7Loads: [Double]?, chronic28Load: Double?, baselineRestingHR: Double?, baselineHRVMs: Double?) {
        let cal = Calendar.current
        // 预计算 28 个自然日时间区间 [startTS, endTS)，零 DateFormatter 跨线程竞争、DST 安全且对数级分桶
        var dayStarts: [UInt32] = []
        dayStarts.reserveCapacity(29)
        for offset in -27...1 {
            guard let d = cal.date(byAdding: .day, value: offset, to: dayStartDate) else {
                return (nil, nil, nil, nil)
            }
            dayStarts.append(UInt32(max(0, d.timeIntervalSince1970)))
        }
        guard dayStarts.count == 29 else { return (nil, nil, nil, nil) }
        let windowStartTS = dayStarts[0]
        let windowEndTS = dayStarts[28]
        let windowStartDate = Date(timeIntervalSince1970: TimeInterval(windowStartTS))
        let futureCapDate = Date(timeIntervalSince1970: TimeInterval(futureCap))

        func dayBucketIndex(for ts: UInt32) -> Int? {
            guard ts >= windowStartTS && ts < windowEndTS && ts <= futureCap else { return nil }
            var lo = 0
            var hi = 27
            while lo <= hi {
                let mid = (lo + hi) >> 1
                if ts < dayStarts[mid] {
                    hi = mid - 1
                } else if ts >= dayStarts[mid + 1] {
                    lo = mid + 1
                } else {
                    return mid
                }
            }
            return nil
        }

        // 1. 按自然日汇总手表每日活动热量与静息心率（同日多份 Summary 按最新时间戳确定性胜出）
        var summaryCalsByDay = Array(repeating: 0, count: 28)
        var minuteCalsByDay = Array(repeating: 0, count: 28)
        var rhrByDay: [(ts: UInt32, rhr: Int)?] = Array(repeating: nil, count: 28)

        for s in allDailySummaries {
            guard let idx = dayBucketIndex(for: s.fileID.timestamp) else { continue }
            if let kcal = s.activeCalories {
                summaryCalsByDay[idx] = max(summaryCalsByDay[idx], Int(kcal))
            }
            if let rhr = s.hrResting, (35...120).contains(rhr) {
                if let existing = rhrByDay[idx] {
                    if s.fileID.timestamp >= existing.ts {
                        rhrByDay[idx] = (s.fileID.timestamp, Int(rhr))
                    }
                } else {
                    rhrByDay[idx] = (s.fileID.timestamp, Int(rhr))
                }
            }
        }
        for m in allMinutes {
            guard let kcal = m.activeCalories, kcal > 0,
                  let idx = dayBucketIndex(for: m.timestamp) else { continue }
            minuteCalsByDay[idx] += kcal
        }

        var loads28: [Double] = []
        loads28.reserveCapacity(28)
        var activeDaysCount = 0
        var activeDaysLoadSum = 0.0
        for idx in 0..<28 {
            let kcal = max(summaryCalsByDay[idx], minuteCalsByDay[idx])
            let load = kcal > 0 ? ((Double(kcal) * 0.22 * 10.0).rounded() / 10.0) : 0.0
            loads28.append(load)
            if load > 0 {
                activeDaysCount += 1
                activeDaysLoadSum += load
            }
        }

        let daily7Loads: [Double]?
        let chronic28Load: Double?
        if activeDaysCount >= 2, loads28.count == 28 {
            daily7Loads = Array(loads28.suffix(7))
            chronic28Load = max(1.0, (activeDaysLoadSum / Double(activeDaysCount) * 10.0).rounded() / 10.0)
        } else {
            daily7Loads = nil
            chronic28Load = nil
        }

        // 2. 静息心率 28 天个人中位数基线（优先使用非今日的历史样本，至少 2 天起算）
        let priorRHRs = rhrByDay.prefix(27).compactMap { $0.map { Double($0.rhr) } }.sorted()
        let allRHRs = rhrByDay.compactMap { $0.map { Double($0.rhr) } }.sorted()
        let rhrPool = priorRHRs.count >= 3 ? priorRHRs : (allRHRs.count >= 2 ? allRHRs : [])
        let baselineRHR: Double? = rhrPool.isEmpty ? nil : medianDouble(rhrPool)

        // 3. 手表实测 Type 1 RR HRV 28 天个人中位数基线（至少 2 晚实测 RR 起算）
        let hrvPool = allSleepFusions
            .filter { $0.wakeTime >= windowStartDate && $0.wakeTime <= futureCapDate && $0.hrv.isAvailable }
            .compactMap { $0.hrv.sdnnMs }
            .sorted()
        let baselineHRV: Double? = hrvPool.count >= 2 ? medianDouble(hrvPool) : nil

        return (daily7Loads, chronic28Load, baselineRHR, baselineHRV)
    }

    private static func medianDouble(_ sorted: [Double]) -> Double {
        guard !sorted.isEmpty else { return 0 }
        let mid = sorted.count / 2
        if sorted.count % 2 == 1 {
            return (sorted[mid] * 10.0).rounded() / 10.0
        }
        return (((sorted[mid - 1] + sorted[mid]) / 2.0) * 10.0).rounded() / 10.0
    }

    private static func buildSleepNightSummary(
        from fusion: SleepFusionResult,
        allFusions: [SleepFusionResult],
        now: Date
    ) -> SleepNightSummary {
        // 默认忠实展示手表原厂分期 `originalSegments`，实验性边界裁剪仅作为可选对照存入 `experimentalAdjustedSegments`
        let segs = fusion.originalSegments
        let totalAsleep: Int = {
            if !segs.isEmpty {
                return segs.filter { $0.stage != .awake }.reduce(0) { $0 + $1.durationMinutes }
            }
            if let f = fusion.originalStats?.totalAsleepMinutes, f > 0 {
                return f
            }
            if let u = fusion.unstagedAsleepMinutes, u > 0 {
                return u
            }
            return 0
        }()
        // 夜间中断证据来源：原厂分期清醒段 > 入睡/醒来事件间隙 > GlacierWatch 估算；均无则标记未知，绝不默认满分
        let eventGapAwakeMins: Int? = {
            guard segs.isEmpty, fusion.unstagedIntervals.count >= 2,
                  let first = fusion.unstagedIntervals.first,
                  let lastEnd = fusion.unstagedIntervals.map(\.end).max() else { return nil }
            let spanMins = Int((lastEnd.timeIntervalSince(first.start) / 60.0).rounded())
            let asleep = fusion.unstagedIntervals.reduce(0) { $0 + $1.durationMinutes }
            return max(0, spanMins - asleep)
        }()
        let awakeMins: Int
        let interruptionAvailable: Bool
        let interruptionIsEstimated: Bool
        if !segs.isEmpty {
            awakeMins = segs.filter { $0.stage == .awake }.reduce(0) { $0 + $1.durationMinutes }
            interruptionAvailable = true
            interruptionIsEstimated = false
        } else if let gap = eventGapAwakeMins {
            awakeMins = gap
            interruptionAvailable = true
            interruptionIsEstimated = false
        } else if let est = fusion.estimatedStages {
            awakeMins = est.awakeMinutes
            interruptionAvailable = true
            interruptionIsEstimated = true
        } else {
            awakeMins = 0
            interruptionAvailable = false
            interruptionIsEstimated = false
        }

        let scoreBasisMins = totalAsleep > 0 ? totalAsleep : Int((fusion.wakeTime.timeIntervalSince(fusion.bedTime) / 60.0).rounded())
        let durScore = fusion.isBedWindowOnly ? 0 : min(50, max(12, Int((Double(scoreBasisMins) / 480.0 * 50.0).rounded())))
        let bedHour = Calendar.current.component(.hour, from: fusion.bedTime)
        let bedScore = fusion.isBedWindowOnly ? 0 : ((bedHour >= 21 || bedHour <= 0) ? 28 : (bedHour == 1 ? 22 : 16))
        let intScore = (fusion.isBedWindowOnly || !interruptionAvailable) ? 0 : max(8, 20 - min(12, awakeMins / 5))
        let totalScore: Int = {
            if fusion.isBedWindowOnly { return 0 }
            if !interruptionAvailable {
                // 缺夜间中断证据：按已知 80 分满分等比折算，不虚增 20/20
                return min(100, Int((Double(durScore + bedScore) / 80.0 * 100.0).rounded()))
            }
            return min(100, durScore + bedScore + intScore)
        }()
        let grade = fusion.isBedWindowOnly ? "窗口" : (totalScore >= 85 ? "高" : (totalScore >= 70 ? "良" : "偏低"))

        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm"
        let bedText = fmt.string(from: fusion.bedTime)

        let cal = Calendar.current
        let dateLabel: String
        if fusion.isNap {
            if cal.isDate(fusion.wakeTime, inSameDayAs: now) {
                dateLabel = "今日小睡"
            } else if cal.isDateInYesterday(fusion.wakeTime) {
                dateLabel = "昨日小睡"
            } else {
                let df = DateFormatter()
                df.dateFormat = "MM/dd"
                dateLabel = "\(df.string(from: fusion.wakeTime)) 小睡"
            }
        } else if cal.isDate(fusion.wakeTime, inSameDayAs: now) || cal.isDateInYesterday(fusion.wakeTime) {
            dateLabel = "昨晚"
        } else {
            let df = DateFormatter()
            df.dateFormat = "MM/dd"
            dateLabel = df.string(from: fusion.wakeTime)
        }

        let hrBuckets = bucketIntoRangeBuckets(fusion.heartRateSamples.map { Double($0.value) }, bucketCount: 14)
        let verifiedResp = fusion.respiratorySamples.filter(\.isVersionVerified).map { Double($0.breathsPerMinute) }
        let respBuckets = bucketIntoRangeBuckets(verifiedResp, bucketCount: 14)

        // 构建多日真实 7 天睡眠柱状图与规律性数组（取最近 7 段非小睡主睡眠；若仅有小睡则取小睡）
        let historyPool = allFusions.filter { !$0.isNap && !$0.isBedWindowOnly }
        let chartSource = Array((historyPool.isEmpty ? allFusions : historyPool).prefix(7).reversed())
        let weekdaySymbols = ["周日", "周一", "周二", "周三", "周四", "周五", "周六"]
        let weeklyBars: [WeeklySleepBar] = chartSource.enumerated().map { idx, item in
            let mins: Int = {
                if !item.originalSegments.isEmpty {
                    return item.originalSegments.filter { $0.stage != .awake }.reduce(0) { $0 + $1.durationMinutes }
                }
                return item.originalStats?.totalAsleepMinutes ?? item.unstagedAsleepMinutes ?? 0
            }()
            let wdayIdx = max(0, min(6, cal.component(.weekday, from: item.wakeTime) - 1))
            let hours = (Double(mins) / 60.0 * 10.0).rounded() / 10.0
            return WeeklySleepBar(id: idx, weekdayLabel: weekdaySymbols[wdayIdx], hours: hours)
        }
        let consistencyHours = weeklyBars.map(\.hours)

        let avgBedtimeText: String = {
            let mainNights = historyPool.prefix(7)
            guard !mainNights.isEmpty else { return bedText }
            let totalMinutes = mainNights.reduce(0.0) { acc, item in
                let h = cal.component(.hour, from: item.bedTime)
                let m = cal.component(.minute, from: item.bedTime)
                let shiftedH = h < 12 ? (h + 24) : h
                return acc + Double(shiftedH * 60 + m)
            }
            let avgMin = Int((totalMinutes / Double(mainNights.count)).rounded()) % (24 * 60)
            return String(format: "%02d:%02d", avgMin / 60, avgMin % 60)
        }()

        return SleepNightSummary(
            id: UUID(),
            title: "\(dateLabel)（手表原厂）",
            bedTime: fusion.bedTime,
            wakeTime: fusion.wakeTime,
            scoreBreakdown: SleepScoreBreakdown(
                totalScore: totalScore,
                gradeText: grade,
                durationScore: durScore,
                durationMax: 50,
                bedtimeScore: bedScore,
                bedtimeMax: 30,
                interruptionScore: intScore,
                interruptionMax: 20,
                commentary: "\(fusion.note) · \(fusion.oxygen.resolutionNote)",
                interruptionAvailable: interruptionAvailable,
                interruptionIsEstimated: interruptionIsEstimated
            ),
            avgSpO2: fusion.oxygen.filteredAverage, // 缺失时保持 nil，绝不捏造 97%
            avgBedtimeText: avgBedtimeText,
            lastBedtimeText: bedText,
            segments: segs,
            respiratoryBuckets: respBuckets,
            sleepHeartRateBuckets: hrBuckets,
            bedtimeConsistencyHours: consistencyHours,
            weeklyBars: weeklyBars,
            unstagedAsleepMinutes: fusion.unstagedAsleepMinutes,
            unstagedIntervals: (fusion.isUnstagedOnly && !fusion.isBedWindowOnly && !fusion.unstagedIntervals.isEmpty) ? fusion.unstagedIntervals : nil,
            stableSessionKey: fusion.stableSessionKey,
            source: .watchOriginal,
            isNap: fusion.isNap,
            isBedWindowOnly: fusion.isBedWindowOnly,
            originalStats: fusion.originalStats,
            experimentalAdjustedSegments: fusion.isExperimentalAdjusted ? fusion.refinedSegments : nil,
            experimentalAdjustmentNote: fusion.experimentalAdjustmentNote,
            sourceFileIDHex: fusion.sourceFileIDHex,
            estimatedSegments: fusion.estimatedStages?.segments,
            estimatedStagesNote: fusion.estimatedStages?.note
        )
    }

    // MARK: - Math & Selection Helpers

    private static func mergeMinuteRecord(
        _ old: ParsedDailyMinuteRecord,
        with new: ParsedDailyMinuteRecord
    ) -> ParsedDailyMinuteRecord {
        ParsedDailyMinuteRecord(
            timestamp: new.timestamp,
            steps: new.steps ?? old.steps,
            activeCalories: new.activeCalories ?? old.activeCalories,
            activityLevel: new.activityLevel ?? old.activityLevel,
            distanceMeters: new.distanceMeters ?? old.distanceMeters,
            heartRate: new.heartRate ?? old.heartRate,
            bodyEnergy: new.bodyEnergy ?? old.bodyEnergy,
            spo2: new.spo2 ?? old.spo2,
            stress: new.stress ?? old.stress
        )
    }

    private static func buildAllSleepFusions(
        sleepDetailsList: [ParsedSleepDetails],
        sleepStagesList: [ParsedSleepStages],
        dailyMinutes: [ParsedDailyMinuteRecord],
        stageMapping: SleepStageEnumMapping
    ) -> [SleepFusionResult] {
        // 1. 按同类严格重叠规则对 SleepDetails 去重（绝不把 12:00-12:20 与 13:00-13:20 两个独立小睡误合并！）
        var dedupDetails: [ParsedSleepDetails] = []
        for item in sleepDetailsList where item.wakeupTime > item.bedTime {
            if let idx = dedupDetails.firstIndex(where: {
                areDuplicateSameTypeSleepRecords(
                    bedA: TimeInterval($0.bedTime), wakeA: TimeInterval($0.wakeupTime),
                    bedB: TimeInterval(item.bedTime), wakeB: TimeInterval(item.wakeupTime)
                )
            }) {
                let prev = dedupDetails[idx]
                let itemRichness = (item.stageSpans.isEmpty ? 0 : 1000) + item.hrSamples.count + item.spo2Samples.count + item.rrPackets.count
                let prevRichness = (prev.stageSpans.isEmpty ? 0 : 1000) + prev.hrSamples.count + prev.spo2Samples.count + prev.rrPackets.count
                if itemRichness > prevRichness || (itemRichness == prevRichness && item.wakeupTime >= prev.wakeupTime) {
                    dedupDetails[idx] = item
                }
            } else {
                dedupDetails.append(item)
            }
        }

        // 2. 按同类严格重叠规则对 SleepStages 去重（过滤空占位文件，绝不误删独立小睡）
        var dedupStages: [ParsedSleepStages] = []
        for item in sleepStagesList where !item.isEmptyNoData && item.wakeupTime > item.bedTime {
            if let idx = dedupStages.firstIndex(where: {
                areDuplicateSameTypeSleepRecords(
                    bedA: TimeInterval($0.bedTime), wakeA: TimeInterval($0.wakeupTime),
                    bedB: TimeInterval(item.bedTime), wakeB: TimeInterval(item.wakeupTime)
                )
            }) {
                let prev = dedupStages[idx]
                if item.stageSpans.count > prev.stageSpans.count
                    || (item.stageSpans.count == prev.stageSpans.count && item.wakeupTime >= prev.wakeupTime) {
                    dedupStages[idx] = item
                }
            } else {
                dedupStages.append(item)
            }
        }

        // 3. 同夜跨文件配对融合，并保留所有未配对的独立 SleepStages 会话
        var usedStageIndices: Set<Int> = []
        var fusions: [SleepFusionResult] = []

        for sd in dedupDetails {
            var matchedStage: ParsedSleepStages? = nil
            if let stIdx = dedupStages.indices.first(where: { idx in
                !usedStageIndices.contains(idx) && areSameSleepSession(
                    bedA: TimeInterval(sd.bedTime), wakeA: TimeInterval(sd.wakeupTime),
                    bedB: TimeInterval(dedupStages[idx].bedTime), wakeB: TimeInterval(dedupStages[idx].wakeupTime)
                )
            }) {
                usedStageIndices.insert(stIdx)
                matchedStage = dedupStages[stIdx]
            }
            if let fusion = fuseSleep(
                sleepDetails: sd,
                sleepStages: matchedStage,
                dailyMinutes: dailyMinutes,
                stageMapping: stageMapping
            ) {
                fusions.append(fusion)
            }
        }

        for (idx, st) in dedupStages.enumerated() where !usedStageIndices.contains(idx) {
            if let fusion = fuseSleep(
                sleepDetails: nil,
                sleepStages: st,
                dailyMinutes: dailyMinutes,
                stageMapping: stageMapping
            ) {
                fusions.append(fusion)
            }
        }

        return fusions.sorted { lhs, rhs in
            if lhs.wakeTime != rhs.wakeTime { return lhs.wakeTime > rhs.wakeTime }
            return lhs.bedTime > rhs.bedTime
        }
    }

    /// 同类文件版本去重：必须存在真实时间重叠（>=50%）或起止几乎一致（<=5 分钟），绝不误并独立午睡！
    static func areDuplicateSameTypeSleepRecords(
        bedA: TimeInterval, wakeA: TimeInterval,
        bedB: TimeInterval, wakeB: TimeInterval
    ) -> Bool {
        guard wakeA > bedA, wakeB > bedB else { return false }
        let overlapStart = max(bedA, bedB)
        let overlapEnd = min(wakeA, wakeB)
        let overlap = max(0.0, overlapEnd - overlapStart)
        let minDur = min(wakeA - bedA, wakeB - bedB)
        if overlap > 0 && minDur > 0 && (overlap / minDur) >= 0.50 {
            return true
        }
        return abs(bedA - bedB) <= 300 && abs(wakeA - wakeB) <= 300
    }

    /// 跨源/跨文件睡眠会话配对：要求真实时间重叠（>=40%）或起止误差 <=15 分钟（不再用 2 小时宽松差误并两个小睡）
    static func areSameSleepSession(
        bedA: TimeInterval, wakeA: TimeInterval,
        bedB: TimeInterval, wakeB: TimeInterval
    ) -> Bool {
        guard wakeA > bedA, wakeB > bedB else { return false }
        let overlapStart = max(bedA, bedB)
        let overlapEnd = min(wakeA, wakeB)
        let overlap = max(0.0, overlapEnd - overlapStart)
        let minDur = min(wakeA - bedA, wakeB - bedB)
        if overlap > 0 && minDur > 0 && (overlap / minDur) >= 0.40 {
            return true
        }
        return abs(bedA - bedB) <= 900 && abs(wakeA - wakeB) <= 900
    }

    /// R5 修复：入睡/醒来状态机严格配对并合并消除重叠区间，绝不重复累计或重叠写入 HealthKit
    private static func buildUnstagedIntervalsFromEvents(falls: [TimeInterval], wakes: [TimeInterval]) -> [UnstagedSleepInterval] {
        var events: [(ts: TimeInterval, isFall: Bool)] = []
        events.reserveCapacity(falls.count + wakes.count)
        for f in falls { events.append((f, true)) }
        for w in wakes { events.append((w, false)) }
        events.sort { lhs, rhs in
            if lhs.ts != rhs.ts { return lhs.ts < rhs.ts }
            // 同一秒优先关闭旧睡眠（wake 在 fall 之前）
            return !lhs.isFall && rhs.isFall
        }

        var rawIntervals: [(start: TimeInterval, end: TimeInterval)] = []
        var activeFallStart: TimeInterval? = nil
        for ev in events {
            if ev.isFall {
                if activeFallStart == nil {
                    activeFallStart = ev.ts
                }
            } else if let start = activeFallStart {
                if ev.ts > start {
                    rawIntervals.append((start, ev.ts))
                }
                activeFallStart = nil
            }
        }

        // 统一去重并合并任何相邻/重叠区间，确保严格单调不重叠
        var merged: [UnstagedSleepInterval] = []
        for iv in rawIntervals {
            let s = Date(timeIntervalSince1970: iv.start)
            let e = Date(timeIntervalSince1970: iv.end)
            if let last = merged.last, s <= last.end {
                if e > last.end {
                    merged[merged.count - 1] = UnstagedSleepInterval(start: last.start, end: e)
                }
            } else {
                merged.append(UnstagedSleepInterval(start: s, end: e))
            }
        }
        return merged
    }

    /// P1-11 修复：严格区分已标准化的 type17Canonical 与原始 sleepStagesRaw，绝不二次映射，未知码返回 nil（绝不伪造成 .core）
    private static func mapSpanToStageKind(
        _ span: ParsedSleepStageSpan,
        mapping: SleepStageEnumMapping
    ) -> SleepStageKind? {
        switch span.source {
        case .type17Canonical:
            return fixedCanonicalToKind(span.canonicalCode)
        case .sleepStagesRaw:
            if mapping.isHardwareVerified {
                return mapping.resolveOptional(rawStage: span.rawStageCode)
            }
            return fixedCanonicalToKind(span.rawStageCode)
        }
    }

    private static func fixedCanonicalToKind(_ code: Int) -> SleepStageKind? {
        switch code {
        case 2: return .deep
        case 3: return .core
        case 4: return .rem
        case 5: return .awake
        default: return nil
        }
    }

    private static func normalizeNonOverlappingSegments(_ segments: [SleepSegment]) -> [SleepSegment] {
        let sorted = segments
            .filter { $0.end > $0.start }
            .sorted { lhs, rhs in
                if lhs.start != rhs.start { return lhs.start < rhs.start }
                return lhs.end < rhs.end
            }
        var out: [SleepSegment] = []
        out.reserveCapacity(sorted.count)
        for seg in sorted {
            if let last = out.last, seg.start < last.end {
                if seg.end > last.end {
                    out.append(SleepSegment(stage: seg.stage, start: last.end, end: seg.end))
                }
                continue
            }
            out.append(seg)
        }
        return out
    }

    private static func bucketIntoRangeBuckets(_ values: [Double], bucketCount: Int) -> [RangeBucket] {
        guard !values.isEmpty, bucketCount > 0 else { return [] }
        let strideSize = max(1, Int(ceil(Double(values.count) / Double(bucketCount))))
        var buckets: [RangeBucket] = []
        var idx = 0
        var id = 0
        while idx < values.count {
            let slice = values[idx..<min(values.count, idx + strideSize)]
            if let lo = slice.min(), let hi = slice.max() {
                buckets.append(RangeBucket(id: id, minVal: lo, maxVal: hi))
                id += 1
            }
            idx += strideSize
        }
        return buckets
    }

    static func median(_ values: [Double]) -> Double {
        let s = values.sorted()
        guard !s.isEmpty else { return 0 }
        let mid = s.count / 2
        if s.count % 2 == 1 {
            return s[mid]
        } else {
            return (s[mid - 1] + s[mid]) / 2.0
        }
    }

    /// 样本标准差（分母固定 N - 1，严格用于 SDNN）
    static func sampleStandardDeviation(_ values: [Double]) -> Double {
        guard values.count >= 2 else { return 0 }
        let mean = values.reduce(0, +) / Double(values.count)
        let sumSq = values.reduce(0.0) { $0 + ($1 - mean) * ($1 - mean) }
        return sqrt(sumSq / Double(values.count - 1))
    }
}
