import Foundation

/// 零未对齐强制解包的安全二进制游标（带严格越界检查）
struct BinaryCursor {
    private let bytes: [UInt8]
    private(set) var offset: Int = 0

    init(_ data: Data) {
        self.bytes = [UInt8](data)
    }

    init(_ bytes: [UInt8]) {
        self.bytes = bytes
    }

    var count: Int { bytes.count }
    var remaining: Int { max(0, bytes.count - offset) }

    mutating func seek(to newOffset: Int) {
        offset = max(0, min(bytes.count, newOffset))
    }

    mutating func skip(_ n: Int) -> Bool {
        guard n >= 0, offset + n <= bytes.count else { return false }
        offset += n
        return true
    }

    func peekU32LE() -> UInt32? {
        guard offset + 4 <= bytes.count else { return nil }
        return UInt32(bytes[offset])
            | (UInt32(bytes[offset + 1]) << 8)
            | (UInt32(bytes[offset + 2]) << 16)
            | (UInt32(bytes[offset + 3]) << 24)
    }

    mutating func readU8() -> UInt8? {
        guard offset + 1 <= bytes.count else { return nil }
        let v = bytes[offset]
        offset += 1
        return v
    }

    mutating func readU16LE() -> UInt16? {
        guard offset + 2 <= bytes.count else { return nil }
        let v = UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
        offset += 2
        return v
    }

    mutating func readI16LE() -> Int16? {
        readU16LE().map { Int16(bitPattern: $0) }
    }

    mutating func readU16BE() -> UInt16? {
        guard offset + 2 <= bytes.count else { return nil }
        let v = (UInt16(bytes[offset]) << 8) | UInt16(bytes[offset + 1])
        offset += 2
        return v
    }

    mutating func readU24LE() -> UInt32? {
        guard offset + 3 <= bytes.count else { return nil }
        let v = UInt32(bytes[offset])
            | (UInt32(bytes[offset + 1]) << 8)
            | (UInt32(bytes[offset + 2]) << 16)
        offset += 3
        return v
    }

    mutating func readU32LE() -> UInt32? {
        guard offset + 4 <= bytes.count else { return nil }
        let v = UInt32(bytes[offset])
            | (UInt32(bytes[offset + 1]) << 8)
            | (UInt32(bytes[offset + 2]) << 16)
            | (UInt32(bytes[offset + 3]) << 24)
        offset += 4
        return v
    }

    mutating func readF32LE() -> Float? {
        readU32LE().map { Float(bitPattern: $0) }
    }

    mutating func readI64LE() -> Int64? {
        guard offset + 8 <= bytes.count else { return nil }
        var v: UInt64 = 0
        for i in 0..<8 {
            v |= UInt64(bytes[offset + i]) << (UInt64(i) * 8)
        }
        offset += 8
        return Int64(bitPattern: v)
    }

    mutating func readBytes(_ n: Int) -> Data? {
        guard n >= 0, offset + n <= bytes.count else { return nil }
        let slice = Data(bytes[offset..<(offset + n)])
        offset += n
        return slice
    }

    mutating func readByteArray(_ n: Int) -> [UInt8]? {
        guard n >= 0, offset + n <= bytes.count else { return nil }
        let slice = Array(bytes[offset..<(offset + n)])
        offset += n
        return slice
    }
}

// MARK: - Parsed Models

struct ParsedDailyMinuteRecord: Equatable, Codable, Sendable {
    let timestamp: UInt32
    let steps: Int?
    let activeCalories: Int?
    let activityLevel: Int?
    let distanceMeters: Int?
    let heartRate: Int?
    let bodyEnergy: Int?
    let spo2: Int?
    let stress: Int?
}

struct ParsedDailyDetails: Equatable, Codable, Sendable {
    let fileID: WatchFileID
    let records: [ParsedDailyMinuteRecord]
    let trailingTruncatedBytes: Int

    var isPartiallyTruncated: Bool { trailingTruncatedBytes > 0 }

    var totalSteps: Int {
        records.compactMap(\.steps).reduce(0, +)
    }

    var movingMinutes: Int {
        // 对齐 Mi Fitness / ACTIVITY.md §6.1: activityHILevel 3..5 为有效活动分钟
        records.compactMap(\.activityLevel).filter { (3...5).contains($0) }.count
    }
}

struct ParsedDailySummary: Equatable, Codable, Sendable {
    let fileID: WatchFileID
    let steps: UInt32?
    let activeCalories: UInt16?
    let hrResting: UInt8?
    let hrMax: UInt8?
    let hrMaxTs: UInt32?
    let hrMin: UInt8?
    let hrMinTs: UInt32?
    let hrAvg: UInt8?
    let stressAvg: UInt8?
    let stressMax: UInt8?
    let stressMin: UInt8?
    let standingBitmap24: UInt32?
    let totalCalories: UInt16?
    let recoveryHours: UInt16?
    let spo2Max: UInt8?
    let spo2MaxTs: UInt32?
    let spo2Min: UInt8?
    let spo2MinTs: UInt32?
    let spo2Avg: UInt8?
    let trainingLoadDay: UInt16?
    let trainingLoadWeek: UInt16?
    let trainingLoadLevel: UInt8?
    let vitalityCurrent: UInt16?

    var standingHours: Int? {
        standingBitmap24.map { Int($0.nonzeroBitCount) }
    }
}

struct TimedU8Sample: Equatable, Codable, Sendable {
    let timestamp: TimeInterval
    let value: Int
}

struct SleepRRPacket: Equatable, Codable, Sendable {
    /// 包起始时间（秒，按 ACTIVITY.md §6.3.2 归一化）
    let timestamp: TimeInterval
    /// 原始 `10ms` 步长解码后的完整槽位序列：
    /// 零值必须保留为 `nil`（显式断点），严禁提前删除塌缩导致 RMSSD 跨缺口配对！
    let slotsMs: [Int?]

    var validBeatCount: Int {
        slotsMs.reduce(0) { $0 + ($1 != nil ? 1 : 0) }
    }
}

struct SleepRespSample: Equatable, Codable, Sendable {
    let timestamp: TimeInterval
    let breathsPerMinute: Int
    /// 仅 v5 经 Gadgetbridge 验证，其余版本标注为实验性
    let isVersionVerified: Bool
    /// Type 10 无单样本精确时间戳，为 10 分钟窗口内均匀推算时间
    let isTimestampEstimated: Bool
}

struct SleepType16Summary: Equatable, Codable, Sendable {
    let timestamp: TimeInterval
    let sleepIndex: Int
    let wakeCount: Int
    let sleepDurationMin: Int
    let wakeDurationMin: Int
    let lightDurationMin: Int
    let remDurationMin: Int
    let deepDurationMin: Int
    let flagsRaw: UInt8
    let unkDurationMinutes: Int
}

enum SleepStageCodeSource: String, Codable, Equatable, Sendable {
    /// 来自 `SleepDetails` Type 17 已映射为标准存储码（2=深, 3=浅, 4=REM, 5=清, 0=非睡眠）
    case type17Canonical
    /// 来自 `SleepStages` v2 原始 `phase` 字节，由融合引擎统一映射一次（严禁二次映射！）
    case sleepStagesRaw
}

struct ParsedSleepStageSpan: Equatable, Codable, Sendable {
    let start: TimeInterval
    let end: TimeInterval
    /// 标准存储码（type17Canonical）或原始 phase 码（sleepStagesRaw）
    let canonicalCode: Int
    let rawStageCode: Int
    let source: SleepStageCodeSource

    var durationMinutes: Int {
        max(1, Int(((end - start) / 60.0).rounded()))
    }
}

struct ParsedSleepDetails: Equatable, Codable, Sendable {
    let fileID: WatchFileID
    let isAwake: UInt8
    let bedTime: UInt32
    let wakeupTime: UInt32
    let sleepQuality: UInt8?
    let bedTime2: UInt32?
    let wakeupTime2: UInt32?
    let hrUnitSeconds: Int?
    let hrSamples: [TimedU8Sample]
    let spo2UnitSeconds: Int?
    let spo2Samples: [TimedU8Sample]
    let rrPackets: [SleepRRPacket]
    let respiratorySamples: [SleepRespSample]
    let fallAsleepEvents: [TimeInterval]
    let wakeUpEvents: [TimeInterval]
    let latestSummary: SleepType16Summary?
    let stageSpans: [ParsedSleepStageSpan]
    let blocksHadRollback: Bool
    let hasStructuralTruncation: Bool
    let streamSkippedBytes: Int
    let streamTruncatedBytes: Int
    let streamPacketCounts: [Int: Int]

    var isPartiallyTruncated: Bool { blocksHadRollback || hasStructuralTruncation || streamTruncatedBytes > 0 }
}

struct ParsedSleepStages: Equatable, Codable, Sendable {
    let fileID: WatchFileID
    let sleepDurationMin: Int
    let bedTime: UInt32
    let wakeupTime: UInt32
    let deepMinutes: Int
    let lightMinutes: Int
    let remMinutes: Int
    let wakeMinutes: Int
    let stageSpans: [ParsedSleepStageSpan]
    let trailingTruncatedBytes: Int
    let isEmptyNoData: Bool

    var isPartiallyTruncated: Bool { trailingTruncatedBytes > 0 }
}

struct ParsedManualSample: Equatable, Codable, Sendable {
    enum Kind: String, Codable, Equatable, Sendable {
        case heartRate
        case spo2
        case stress
        case temperatureC
    }

    let timestamp: UInt32
    let kind: Kind
    let value: Double
}

struct ParsedManualSamples: Equatable, Codable, Sendable {
    let fileID: WatchFileID
    let samples: [ParsedManualSample]
    let rejectedOutOfRangeCount: Int
}

enum ParsedActivityFile: Equatable, Sendable {
    case empty(WatchFileID)
    case dailyDetails(ParsedDailyDetails)
    case dailySummary(ParsedDailySummary)
    case sleepDetails(ParsedSleepDetails)
    case sleepStages(ParsedSleepStages)
    case manualSamples(ParsedManualSamples)

    var fileID: WatchFileID {
        switch self {
        case .empty(let id): return id
        case .dailyDetails(let d): return d.fileID
        case .dailySummary(let s): return s.fileID
        case .sleepDetails(let s): return s.fileID
        case .sleepStages(let s): return s.fileID
        case .manualSamples(let m): return m.fileID
        }
    }

    var shortSummary: String {
        switch self {
        case .empty:
            return "空文件 (0 条记录)"
        case .dailyDetails(let d):
            let hrCount = d.records.compactMap(\.heartRate).count
            let spo2Count = d.records.compactMap(\.spo2).count
            let trunc = d.trailingTruncatedBytes > 0 ? " · 尾部截断 \(d.trailingTruncatedBytes)B" : ""
            return "分钟记录 \(d.records.count) 条 · 步数 \(d.totalSteps) · HR \(hrCount) · SpO₂ \(spo2Count)\(trunc)"
        case .dailySummary(let s):
            return "摘要 步数=\(s.steps.map(String.init) ?? "-") 静息HR=\(s.hrResting.map(String.init) ?? "-") SpO₂均=\(s.spo2Avg.map(String.init) ?? "-")"
        case .sleepDetails(let s):
            let rrTotal = s.rrPackets.reduce(0) { $0 + $1.validBeatCount }
            let warn = s.isPartiallyTruncated ? " · 部分恢复" : ""
            return "睡眠段 \(s.stageSpans.count) · HR \(s.hrSamples.count) · SpO₂ \(s.spo2Samples.count) · RR \(rrTotal) 搏\(warn)"
        case .sleepStages(let s):
            if s.isEmptyNoData { return "睡眠分期无有效数据" }
            let trunc = s.trailingTruncatedBytes > 0 ? " · 尾字节 \(s.trailingTruncatedBytes)B" : ""
            return "睡眠分期 \(s.stageSpans.count) 段 · 总时长 \(s.sleepDurationMin) 分钟\(trunc)"
        case .manualSamples(let m):
            return "手动测量 \(m.samples.count) 条"
        }
    }
}

/// 严格四分解析结果：区分完整成功、可恢复的部分截断、未支持版本/类型与结构损坏
enum ActivityParseResult: Equatable, Sendable {
    case success(ParsedActivityFile)
    case partial(ParsedActivityFile, offset: Int, reason: String)
    case unsupportedVersion(fileID: WatchFileID, detail: String)
    case corrupted(fileID: WatchFileID?, offset: Int, reason: String)
}

// MARK: - Fault-Tolerant Multi-Version Binary Parsers

enum XiaomiActivityParsers {

    /// 解析完整原始文件 `id(7) | pad(1) | body | crc32(4)`（不假设零起始索引）
    static func parse(rawData: Data) -> ActivityParseResult {
        let rawBytes = [UInt8](rawData)
        guard rawBytes.count >= 12 else {
            return .corrupted(fileID: nil, offset: 0, reason: "文件不足 12 字节 (\(rawBytes.count)B)")
        }
        guard let fileID = WatchFileID(rawData: Data(rawBytes[0..<7])) else {
            return .corrupted(fileID: nil, offset: 0, reason: "7B FileID 解析失败")
        }

        let crcStart = rawBytes.count - 4
        let crcExpected = UInt32(rawBytes[crcStart])
            | (UInt32(rawBytes[crcStart + 1]) << 8)
            | (UInt32(rawBytes[crcStart + 2]) << 16)
            | (UInt32(rawBytes[crcStart + 3]) << 24)
        let crcComputed = ActivityL2Assembler.fastCRC32(Data(rawBytes[0..<crcStart]))
        guard crcComputed == crcExpected else {
            return .corrupted(
                fileID: fileID,
                offset: crcStart,
                reason: String(format: "CRC-32 不匹配 (expected=0x%08X computed=0x%08X)", crcExpected, crcComputed)
            )
        }

        if rawBytes.count == 12 {
            return .success(.empty(fileID))
        }

        let padByte = rawBytes[7]
        let body = Data(rawBytes[8..<crcStart])

        guard fileID.category == .activity else {
            return .unsupportedVersion(
                fileID: fileID,
                detail: "运动文件 (\(fileID.humanLabel)) 已无损归档，阶段 1 暂不解析 SPORTS 载荷"
            )
        }

        switch (fileID.subtype, fileID.detailType) {
        case (WatchFileID.ActivitySubtype.daily, .details):
            return parseDailyDetails(fileID: fileID, body: body)
        case (WatchFileID.ActivitySubtype.daily, .summary):
            return parseDailySummary(fileID: fileID, body: body)
        case (WatchFileID.ActivitySubtype.sleep, _):
            return parseSleepDetails(fileID: fileID, body: body)
        case (WatchFileID.ActivitySubtype.sleepStages, .details):
            return parseSleepStages(fileID: fileID, body: body)
        case (WatchFileID.ActivitySubtype.manualSamples, .details):
            return parseManualSamples(fileID: fileID, padByte: padByte, body: body)
        default:
            return .unsupportedVersion(
                fileID: fileID,
                detail: "暂未支持的文件类型 \(fileID.humanLabel)"
            )
        }
    }

    // MARK: - 1. DailyDetails (`ACTIVITY / 0x00 / DETAILS`, v1–v4)

    static func parseDailyDetails(fileID: WatchFileID, body: Data) -> ActivityParseResult {
        let headerLen: Int
        switch fileID.version {
        case 1, 2: headerLen = 4
        case 3: headerLen = 5
        case 4: headerLen = 6
        default:
            return .unsupportedVersion(fileID: fileID, detail: "DailyDetails 不支持版本 v\(fileID.version)")
        }

        var cursor = BinaryCursor(body)
        guard let header = cursor.readByteArray(headerLen) else {
            return .corrupted(fileID: fileID, offset: 8, reason: "DailyDetails 头部被截断")
        }

        func nibble(_ group: Int) -> UInt8 {
            let idx = group / 2
            guard idx < header.count else { return 0 }
            let byte = header[idx]
            return (group % 2 == 0) ? (byte >> 4) : (byte & 0x0F)
        }

        func hasGroup(_ g: Int) -> Bool { (nibble(g) & 0x08) != 0 }
        func slotValid(_ g: Int, _ slot: Int) -> Bool {
            let mask: UInt8 = (slot == 0) ? 0x04 : (slot == 1 ? 0x02 : 0x01)
            return (nibble(g) & mask) != 0
        }

        // 严格对齐 ACTIVITY.md §5.2: start 从最高位计起
        func extractMSB(_ value: UInt32, width: Int, start: Int, count: Int) -> Int {
            let shift = width - start - count
            let mask: UInt32 = (1 << count) - 1
            return Int((value >> shift) & mask)
        }

        let maxGroup = (fileID.version <= 2) ? 6 : (fileID.version == 3 ? 8 : 10)
        let anyGroupPresent = (0...maxGroup).contains { hasGroup($0) }
        guard anyGroupPresent else {
            let parsed = ParsedDailyDetails(fileID: fileID, records: [], trailingTruncatedBytes: cursor.remaining)
            if cursor.remaining > 0 {
                return .partial(.dailyDetails(parsed), offset: 8 + cursor.offset, reason: "DailyDetails 无有效组但存在 \(cursor.remaining)B 剩余字节")
            }
            return .success(.dailyDetails(parsed))
        }

        var records: [ParsedDailyMinuteRecord] = []
        var minuteIndex: UInt32 = 0
        var trailingBytes = 0
        var truncatedOffset = 8 + cursor.offset

        while cursor.remaining > 0 {
            let recordStart = cursor.offset
            var hasExtraByte = false
            var steps: Int? = nil
            var activeCal: Int? = nil
            var activityLevel: Int? = nil
            var distance: Int? = nil
            var hr: Int? = nil
            var energy: Int? = nil
            var spo2: Int? = nil
            var stress: Int? = nil

            if hasGroup(0) {
                guard let v = cursor.readU16LE() else { trailingBytes = cursor.count - recordStart; truncatedOffset = 8 + recordStart; break }
                if slotValid(0, 1) { hasExtraByte = (extractMSB(UInt32(v), width: 16, start: 1, count: 1) != 0) }
                if slotValid(0, 2) { steps = extractMSB(UInt32(v), width: 16, start: 2, count: 14) }
            }

            if hasGroup(1) {
                guard let v = cursor.readU8() else { trailingBytes = cursor.count - recordStart; truncatedOffset = 8 + recordStart; break }
                if slotValid(1, 1) { activeCal = extractMSB(UInt32(v), width: 8, start: 2, count: 6) }
            }

            if hasGroup(2) {
                guard let v = cursor.readU8() else { trailingBytes = cursor.count - recordStart; truncatedOffset = 8 + recordStart; break }
                if slotValid(2, 0) { activityLevel = extractMSB(UInt32(v), width: 8, start: 0, count: 3) }
            }

            if hasGroup(3) {
                guard let v = cursor.readU16LE() else { trailingBytes = cursor.count - recordStart; truncatedOffset = 8 + recordStart; break }
                if slotValid(3, 0) { distance = Int(v) }
            }

            if hasGroup(4) {
                guard let v = cursor.readU8() else { trailingBytes = cursor.count - recordStart; truncatedOffset = 8 + recordStart; break }
                if slotValid(4, 0) && v >= 10 && v <= 250 { hr = Int(v) }
            }

            if hasGroup(5) {
                guard let v = cursor.readU8() else { trailingBytes = cursor.count - recordStart; truncatedOffset = 8 + recordStart; break }
                if slotValid(5, 0) && v > 0 { energy = Int(v) }
            }

            if hasGroup(6) {
                guard cursor.readU16LE() != nil else { trailingBytes = cursor.count - recordStart; truncatedOffset = 8 + recordStart; break }
            }

            // v1/v2 额外字节紧跟 g6 之后
            if fileID.version <= 2 && hasExtraByte {
                guard cursor.readU8() != nil else { trailingBytes = cursor.count - recordStart; truncatedOffset = 8 + recordStart; break }
            }

            // v3/v4: g7 (SpO2), g8 (stress), 然后才是额外字节
            if fileID.version >= 3 {
                if hasGroup(7) {
                    guard let v = cursor.readU8() else { trailingBytes = cursor.count - recordStart; truncatedOffset = 8 + recordStart; break }
                    if slotValid(7, 0) && v >= 50 && v <= 100 { spo2 = Int(v) }
                }
                if hasGroup(8) {
                    guard let v = cursor.readU8() else { trailingBytes = cursor.count - recordStart; truncatedOffset = 8 + recordStart; break }
                    if slotValid(8, 0) && v != 255 && v > 0 && v <= 100 { stress = Int(v) }
                }
                if hasExtraByte {
                    guard cursor.readU8() != nil else { trailingBytes = cursor.count - recordStart; truncatedOffset = 8 + recordStart; break }
                }
            }

            if fileID.version >= 4 {
                if hasGroup(9) {
                    guard cursor.readU16LE() != nil else { trailingBytes = cursor.count - recordStart; truncatedOffset = 8 + recordStart; break }
                }
                if hasGroup(10) {
                    guard cursor.readU16LE() != nil else { trailingBytes = cursor.count - recordStart; truncatedOffset = 8 + recordStart; break }
                }
            }

            guard cursor.offset > recordStart else { break }

            let ts = fileID.timestamp &+ (minuteIndex &* 60)
            records.append(ParsedDailyMinuteRecord(
                timestamp: ts,
                steps: steps,
                activeCalories: activeCal,
                activityLevel: activityLevel,
                distanceMeters: distance,
                heartRate: hr,
                bodyEnergy: energy,
                spo2: spo2,
                stress: stress
            ))
            minuteIndex &+= 1
        }

        let parsed = ParsedDailyDetails(
            fileID: fileID,
            records: records,
            trailingTruncatedBytes: trailingBytes
        )
        if trailingBytes > 0 {
            return .partial(
                .dailyDetails(parsed),
                offset: truncatedOffset,
                reason: "DailyDetails 尾部截断 \(trailingBytes)B（已保留前 \(records.count) 条完整记录）"
            )
        }
        return .success(.dailyDetails(parsed))
    }

    // MARK: - 2. DailySummary (`ACTIVITY / 0x00 / SUMMARY`, v3–v5)

    static func parseDailySummary(fileID: WatchFileID, body: Data) -> ActivityParseResult {
        let bitmapLen: Int
        let maxSlots: Int
        switch fileID.version {
        case 3, 4:
            bitmapLen = 3
            maxSlots = 21
        case 5:
            bitmapLen = 4
            maxSlots = 32
        default:
            return .unsupportedVersion(fileID: fileID, detail: "DailySummary 不支持版本 v\(fileID.version)")
        }

        var cursor = BinaryCursor(body)
        guard let bitmap = cursor.readByteArray(bitmapLen) else {
            return .corrupted(fileID: fileID, offset: 8, reason: "DailySummary 位图头被截断")
        }

        func valid(_ i: Int) -> Bool {
            validMSB(bitmap, index: i)
        }

        // 必选基础 21 槽位（41 字节），无论位图有效与否必须消耗对应字节
        guard let s0 = cursor.readU32LE(),
              let s1 = cursor.readU16LE(),
              cursor.readU8() != nil,       // slot 2 reserved
              let s3 = cursor.readU8(),
              let s4 = cursor.readU8(),
              let s5 = cursor.readU32LE(),
              let s6 = cursor.readU8(),
              let s7 = cursor.readU32LE(),
              let s8 = cursor.readU8(),
              let s9 = cursor.readU8(),
              let s10 = cursor.readU8(),
              let s11 = cursor.readU8(),
              let s12 = cursor.readU24LE(),
              let s13 = cursor.readU16LE(),
              let s14 = cursor.readU16LE(),
              cursor.readU8() != nil,       // slot 15 reserved
              let s16 = cursor.readU8(),
              let s17 = cursor.readU32LE(),
              let s18 = cursor.readU8(),
              let s19 = cursor.readU32LE(),
              let s20 = cursor.readU8() else {
            return .corrupted(fileID: fileID, offset: 8 + cursor.offset, reason: "DailySummary 基础 21 槽位截断")
        }

        var loadDay: UInt16? = nil
        var loadWeek: UInt16? = nil
        var loadLevel: UInt8? = nil
        var vitalityCurrent: UInt16? = nil

        // R3 修复：v5 仅允许在已知合法布局边界结束（完整 32 槽位 / 57B 字段，或实测 Band 10 Pro 的 30 槽位 / 53B 字段），
        // 且位图中声明有效的后续槽位绝不允许缺失！
        if maxSlots > 21 {
            let v5Widths = [2, 2, 1, 1, 1, 1, 2, 1, 1, 2, 2] // slots 21..31
            var stoppedAtSlot: Int? = nil
            for (idx, width) in v5Widths.enumerated() {
                let slotIdx = 21 + idx
                if cursor.remaining == 0 {
                    stoppedAtSlot = slotIdx
                    break
                }
                guard cursor.remaining >= width else {
                    return .corrupted(fileID: fileID, offset: 8 + cursor.offset, reason: "DailySummary v5 槽位 \(slotIdx) 中途截断")
                }
                switch slotIdx {
                case 21:
                    if let v = cursor.readU16LE(), valid(21) { loadDay = v }
                case 22:
                    if let v = cursor.readU16LE(), valid(22) { loadWeek = v }
                case 23:
                    if let v = cursor.readU8(), valid(23) { loadLevel = v }
                case 27:
                    if let v = cursor.readU16LE(), valid(27) { vitalityCurrent = v }
                default:
                    _ = cursor.skip(width)
                }
            }
            if let stopSlot = stoppedAtSlot {
                let isKnownShortLayout = (stopSlot == 30) // 4B bitmap + 53B fields (slots 0..29)
                let anyMissingValidBit = (stopSlot..<32).contains { valid($0) }
                if !isKnownShortLayout || anyMissingValidBit {
                    return .corrupted(
                        fileID: fileID,
                        offset: 8 + cursor.offset,
                        reason: "DailySummary v5 在槽位 \(stopSlot) 提前结束（非已确认布局或缺失位图声明有效字段）"
                    )
                }
            }
        }

        let summary = ParsedDailySummary(
            fileID: fileID,
            steps: valid(0) ? s0 : nil,
            activeCalories: valid(1) ? s1 : nil,
            hrResting: valid(3) ? s3 : nil,
            hrMax: valid(4) ? s4 : nil,
            hrMaxTs: valid(5) ? s5 : nil,
            hrMin: valid(6) ? s6 : nil,
            hrMinTs: valid(7) ? s7 : nil,
            hrAvg: valid(8) ? s8 : nil,
            stressAvg: valid(9) ? s9 : nil,
            stressMax: valid(10) ? s10 : nil,
            stressMin: valid(11) ? s11 : nil,
            standingBitmap24: valid(12) ? s12 : nil,
            totalCalories: valid(13) ? s13 : nil,
            recoveryHours: valid(14) ? s14 : nil,
            spo2Max: valid(16) ? s16 : nil,
            spo2MaxTs: valid(17) ? s17 : nil,
            spo2Min: valid(18) ? s18 : nil,
            spo2MinTs: valid(19) ? s19 : nil,
            spo2Avg: valid(20) ? s20 : nil,
            trainingLoadDay: loadDay,
            trainingLoadWeek: loadWeek,
            trainingLoadLevel: loadLevel,
            vitalityCurrent: vitalityCurrent
        )
        return .success(.dailySummary(summary))
    }

    // MARK: - 3. SleepDetails (`ACTIVITY / 0x08 / any detail`, v1–v6)

    static func parseSleepDetails(fileID: WatchFileID, body: Data) -> ActivityParseResult {
        let ver = fileID.version
        let bitmapLen: Int
        switch ver {
        case 1...4: bitmapLen = 1
        case 5: bitmapLen = 2
        case 6: bitmapLen = 3
        default:
            return .unsupportedVersion(fileID: fileID, detail: "SleepDetails 不支持版本 v\(ver)")
        }

        var cursor = BinaryCursor(body)
        guard let bitmap = cursor.readByteArray(bitmapLen),
              let isAwake = cursor.readU8(),
              let bedTime = cursor.readU32LE(),
              let wakeupTime = cursor.readU32LE() else {
            return .corrupted(fileID: fileID, offset: 8 + cursor.offset, reason: "SleepDetails 固定头截断")
        }

        func valid(_ i: Int) -> Bool { validMSB(bitmap, index: i) }

        var sleepQuality: UInt8? = nil
        if ver >= 4 && valid(3) {
            guard let q = cursor.readU8() else {
                return .corrupted(fileID: fileID, offset: 8 + cursor.offset, reason: "SleepDetails sleepQuality 截断")
            }
            sleepQuality = q
        }

        var bedTime2: UInt32? = nil
        var wakeupTime2: UInt32? = nil
        if ver >= 5 {
            guard cursor.skip(9),
                  let b2 = cursor.readU32LE(),
                  let w2 = cursor.readU32LE() else {
                return .corrupted(fileID: fileID, offset: 8 + cursor.offset, reason: "SleepDetails v5/v6 扩展头截断")
            }
            bedTime2 = b2
            wakeupTime2 = w2
        }
        if ver == 6 {
            guard cursor.skip(24) else {
                return .corrupted(fileID: fileID, offset: 8 + cursor.offset, reason: "SleepDetails v6 24B 扩展区截断")
            }
        }

        let hrBit: Int
        let spo2Bit: Int
        let snoreBit: Int?
        switch ver {
        case 1, 2:
            hrBit = 3; spo2Bit = 4; snoreBit = nil
        case 3:
            hrBit = 3; spo2Bit = 4; snoreBit = 5
        case 4:
            hrBit = 4; spo2Bit = 5; snoreBit = 6
        default:
            hrBit = 9; spo2Bit = 10; snoreBit = 11
        }

        let blocksStartOffset = cursor.offset
        var hrUnit: Int? = nil
        var hrSamples: [TimedU8Sample] = []
        var spo2Unit: Int? = nil
        var spo2Samples: [TimedU8Sample] = []
        var blocksFailed = false

        func readU8Block(minValid: Int, maxValid: Int) -> (unit: Int, samples: [TimedU8Sample])? {
            guard let u = cursor.readI16LE(), let c = cursor.readI16LE(), u >= 0, c >= 0 else {
                return nil
            }
            let unit = Int(u)
            let count = Int(c)
            let firstTs: UInt32
            if count > 0 && ver >= 2 {
                guard let f = cursor.readU32LE() else { return nil }
                firstTs = f
            } else {
                firstTs = bedTime
            }
            guard let rawSamples = cursor.readByteArray(count) else { return nil }
            var out: [TimedU8Sample] = []
            out.reserveCapacity(count)
            for (idx, val) in rawSamples.enumerated() {
                let iv = Int(val)
                if iv >= minValid && iv <= maxValid {
                    let t = TimeInterval(firstTs) + TimeInterval(unit) * TimeInterval(idx)
                    out.append(TimedU8Sample(timestamp: t, value: iv))
                }
            }
            return (unit, out)
        }

        func skipSnoreBlock() -> Bool {
            guard let u = cursor.readI16LE(), let c = cursor.readI16LE(), u >= 0, c >= 0 else {
                return false
            }
            let count = Int(c)
            if count > 0 && ver >= 2 {
                guard cursor.readU32LE() != nil else { return false }
            }
            let elemBytes = (ver == 6) ? 2 : 4
            return cursor.skip(count * elemBytes)
        }

        if valid(hrBit) {
            if let blk = readU8Block(minValid: 10, maxValid: 250) {
                hrUnit = blk.unit
                hrSamples = blk.samples
            } else {
                blocksFailed = true
            }
        }
        if !blocksFailed && valid(spo2Bit) {
            if let blk = readU8Block(minValid: 50, maxValid: 100) {
                spo2Unit = blk.unit
                spo2Samples = blk.samples
            } else {
                blocksFailed = true
            }
        }
        if !blocksFailed, let sb = snoreBit, valid(sb) {
            if !skipSnoreBlock() {
                blocksFailed = true
            }
        }

        // 对齐 ACTIVITY.md §6.3.1 v6 容错：若块溢出或结束处未对齐魔数 `FB FA FC FF`，回滚到块起点保住分期流
        let magicLE: UInt32 = 0xFFFC_FAFB
        var blocksHadRollback = false
        if blocksFailed || (ver == 6 && cursor.remaining >= 17 && cursor.peekU32LE() != magicLE) {
            cursor.seek(to: blocksStartOffset)
            hrUnit = nil
            hrSamples.removeAll()
            spo2Unit = nil
            spo2Samples.removeAll()
            blocksHadRollback = true
        }

        // 对齐 ACTIVITY.md §6.3.2 (`SleepDetailsParser.java:206, 209, 227-230`):
        // 混合端序头：magic `FB FA FC FF` (0..3) | headerLen u8 (4, 常规 17) | ts i64 LE (5..12) | parity u8 (13) | type u8 (14) | dataLen u16 BE (15..16) | payload (BE)
        let noPayloadTypes: Set<UInt8> = [2, 3, 9, 12, 13, 14, 15, 18, 19]
        var rrPackets: [SleepRRPacket] = []
        var respSamples: [SleepRespSample] = []
        var fallAsleepEvents: [TimeInterval] = []
        var wakeUpEvents: [TimeInterval] = []
        var latestSummary: SleepType16Summary? = nil
        var type17ByStartTS: [Int64: (tsSec: TimeInterval, spans: [ParsedSleepStageSpan])] = [:]
        var skippedBytes = 0
        var truncatedBytes = 0
        var hasStructuralTruncation = false
        var brokeOnTruncation = false
        var truncatedOffset = 8 + cursor.offset
        var packetCounts: [Int: Int] = [:]

        func recordTruncation(offset: Int, bytes: Int) {
            if !hasStructuralTruncation {
                truncatedOffset = offset
            }
            hasStructuralTruncation = true
            truncatedBytes += bytes
        }

        while cursor.remaining >= 17 {
            if cursor.peekU32LE() != magicLE {
                _ = cursor.skip(1)
                skippedBytes += 1
                continue
            }

            let pktStart = cursor.offset
            _ = cursor.readU32LE() // magic
            guard let headerLen = cursor.readU8(),
                  let rawTS = cursor.readI64LE(),
                  cursor.readU8() != nil, // parity
                  let pType = cursor.readU8(),
                  let dataLen = cursor.readU16BE() else {
                recordTruncation(offset: 8 + pktStart, bytes: cursor.count - pktStart)
                brokeOnTruncation = true
                break
            }

            // 校验 headerLen（规范常规为 17；大于 17 且合理时跳过额外头字节，小于 17 视为异常头跳过魔数继续同步）
            if headerLen < 17 || headerLen > 64 {
                cursor.seek(to: pktStart + 1)
                skippedBytes += 1
                continue
            }
            if headerLen > 17 {
                let extraHeader = Int(headerLen) - 17
                guard cursor.skip(extraHeader) else {
                    recordTruncation(offset: 8 + pktStart, bytes: cursor.count - pktStart)
                    brokeOnTruncation = true
                    break
                }
            }

            packetCounts[Int(pType), default: 0] += 1
            let tsSec = normalizeSleepPacketTimestamp(rawTS, packetType: pType)

            if noPayloadTypes.contains(pType) {
                if pType == 2 {
                    fallAsleepEvents.append(tsSec)
                } else if pType == 3 {
                    wakeUpEvents.append(tsSec)
                }
                continue
            }

            let len = Int(dataLen)
            guard cursor.remaining >= len, let payload = cursor.readByteArray(len) else {
                // R2 修复：即使 remaining == 0 也必须标记结构截断，且通过 brokeOnTruncation 防止循环后重复累计或覆盖首次偏移！
                recordTruncation(offset: 8 + pktStart, bytes: cursor.remaining)
                brokeOnTruncation = true
                break
            }

            switch pType {
            case 1:
                // P0-1 红线修复：保留所有原始槽位，0 映射为 nil（显式断点），绝不删除塌缩！
                let slots: [Int?] = payload.map { byte in
                    let ms = Int(byte) * 10
                    return ms > 0 ? ms : nil
                }
                if slots.contains(where: { $0 != nil }) {
                    rrPackets.append(SleepRRPacket(timestamp: tsSec, slotsMs: slots))
                }

            case 10:
                // 对齐 ACTIVITY.md §6.3.2: 每 4B 一条，偏移 +1（0-based，即第 2 字节）为呼吸率 bpm (1..40)，ts 为 10 分钟窗口结束时间
                if payload.count % 4 != 0 {
                    recordTruncation(offset: 8 + pktStart, bytes: payload.count % 4)
                }
                let n = payload.count / 4
                if n > 0 {
                    let windowStart = tsSec - 600.0
                    for i in 0..<n {
                        let bpm = Int(payload[i * 4 + 1])
                        if (1...40).contains(bpm) {
                            let sampleTS = windowStart + Double(((i + 1) * 600) / (n + 1))
                            respSamples.append(SleepRespSample(
                                timestamp: sampleTS,
                                breathsPerMinute: bpm,
                                isVersionVerified: ver == 5,
                                isTimestampEstimated: true
                            ))
                        }
                    }
                }

            case 16:
                if payload.count < 13 {
                    recordTruncation(offset: 8 + pktStart, bytes: payload.count)
                } else {
                    let sleepIndex = Int(payload[0] >> 4)
                    let wakeCount = Int(payload[0] & 0x0F)
                    let sleepDur = Int((UInt16(payload[1]) << 8) | UInt16(payload[2]))
                    let wakeDur  = Int((UInt16(payload[3]) << 8) | UInt16(payload[4]))
                    let lightDur = Int((UInt16(payload[5]) << 8) | UInt16(payload[6]))
                    let remDur   = Int((UInt16(payload[7]) << 8) | UInt16(payload[8]))
                    let deepDur  = Int((UInt16(payload[9]) << 8) | UInt16(payload[10]))
                    let flagsRaw = payload[11]
                    let unkDur   = Int(payload[12])
                    latestSummary = SleepType16Summary(
                        timestamp: tsSec,
                        sleepIndex: sleepIndex,
                        wakeCount: wakeCount,
                        sleepDurationMin: sleepDur,
                        wakeDurationMin: wakeDur,
                        lightDurationMin: lightDur,
                        remDurationMin: remDur,
                        deepDurationMin: deepDur,
                        flagsRaw: flagsRaw,
                        unkDurationMinutes: unkDur
                    )
                }

            case 17:
                // 大端 u16 分期字：高 4 位为原始分期，低 12 位为分钟数；每个 ts 保留最后一次到达的 17 包
                if payload.count % 2 != 0 {
                    recordTruncation(offset: 8 + pktStart, bytes: 1)
                }
                let wordCount = payload.count / 2
                var spans: [ParsedSleepStageSpan] = []
                spans.reserveCapacity(wordCount)
                var currentStart = tsSec
                for i in 0..<wordCount {
                    let word = (UInt16(payload[i * 2]) << 8) | UInt16(payload[i * 2 + 1])
                    let rawStage = Int(word >> 12)
                    let minutes = Int(word & 0x0FFF)
                    guard minutes > 0 else { continue }
                    let end = currentStart + Double(minutes * 60)
                    let canonical = mapType17RawStageToCanonical(rawStage)
                    spans.append(ParsedSleepStageSpan(
                        start: currentStart,
                        end: end,
                        canonicalCode: canonical,
                        rawStageCode: rawStage,
                        source: .type17Canonical
                    ))
                    currentStart = end
                }
                type17ByStartTS[rawTS] = (tsSec: tsSec, spans: spans)

            default:
                break
            }
        }

        // R2 修复：仅在正常退出循环且仍有 1..16B 残留时累计尾部截断，绝不重复累计或覆盖首次包错误偏移
        if !brokeOnTruncation && cursor.remaining > 0 {
            recordTruncation(offset: 8 + cursor.offset, bytes: cursor.remaining)
        }

        // 合并各独立入睡时间点的最终 type-17 分期，并按时间排序消除跨组重叠
        let orderedGroups = type17ByStartTS.values.sorted { $0.tsSec < $1.tsSec }
        let finalSpans = normalizeNonOverlappingSpans(orderedGroups.flatMap(\.spans))

        let parsed = ParsedSleepDetails(
            fileID: fileID,
            isAwake: isAwake,
            bedTime: bedTime,
            wakeupTime: wakeupTime,
            sleepQuality: sleepQuality,
            bedTime2: bedTime2,
            wakeupTime2: wakeupTime2,
            hrUnitSeconds: hrUnit,
            hrSamples: hrSamples,
            spo2UnitSeconds: spo2Unit,
            spo2Samples: spo2Samples,
            rrPackets: rrPackets,
            respiratorySamples: respSamples,
            fallAsleepEvents: fallAsleepEvents,
            wakeUpEvents: wakeUpEvents,
            latestSummary: latestSummary,
            stageSpans: finalSpans,
            blocksHadRollback: blocksHadRollback,
            hasStructuralTruncation: hasStructuralTruncation,
            streamSkippedBytes: skippedBytes,
            streamTruncatedBytes: truncatedBytes,
            streamPacketCounts: packetCounts
        )

        if parsed.isPartiallyTruncated {
            let reason = blocksHadRollback
                ? "SleepDetails 数据块异常回滚（已保留流包分期）"
                : "SleepDetails 流包结构异常或截断 (\(truncatedBytes)B)"
            return .partial(.sleepDetails(parsed), offset: truncatedOffset, reason: reason)
        }
        return .success(.sleepDetails(parsed))
    }

    // MARK: - 4. SleepStages (`ACTIVITY / 0x03 / DETAILS`, v2)

    static func parseSleepStages(fileID: WatchFileID, body: Data) -> ActivityParseResult {
        guard fileID.version == 2 else {
            return .unsupportedVersion(fileID: fileID, detail: "SleepStages 仅支持 v2，当前为 v\(fileID.version)")
        }

        var cursor = BinaryCursor(body)
        guard cursor.skip(7),
              let sleepDur = cursor.readI16LE(),
              let bedTime = cursor.readU32LE(),
              let wakeupTime = cursor.readU32LE(),
              cursor.skip(3),
              let deepMin = cursor.readI16LE(),
              let lightMin = cursor.readI16LE(),
              let remMin = cursor.readI16LE(),
              let wakeMin = cursor.readI16LE(),
              cursor.skip(1) else {
            return .corrupted(fileID: fileID, offset: 8 + cursor.offset, reason: "SleepStages v2 固定 29B 头截断")
        }

        if bedTime == 0 || wakeupTime == 0 || sleepDur <= 0 || wakeupTime <= bedTime {
            return .success(.sleepStages(ParsedSleepStages(
                fileID: fileID,
                sleepDurationMin: max(0, Int(sleepDur)),
                bedTime: bedTime,
                wakeupTime: wakeupTime,
                deepMinutes: max(0, Int(deepMin)),
                lightMinutes: max(0, Int(lightMin)),
                remMinutes: max(0, Int(remMin)),
                wakeMinutes: max(0, Int(wakeMin)),
                stageSpans: [],
                trailingTruncatedBytes: 0,
                isEmptyNoData: true
            )))
        }

        var rawTransitions: [(ts: UInt32, phase: Int)] = []
        while cursor.remaining >= 5 {
            guard let ts = cursor.readU32LE(), let phase = cursor.readU8() else { break }
            rawTransitions.append((ts, Int(phase)))
        }
        let trailingBytes = cursor.remaining
        let truncOffset = 8 + cursor.offset

        // 排序并合并同一时间戳的重复状态（保留最后一个），同时裁剪至 [bedTime, wakeupTime]
        let sorted = rawTransitions.sorted { $0.ts < $1.ts }
        var deduped: [(ts: TimeInterval, phase: Int)] = []
        for item in sorted {
            let t = TimeInterval(item.ts)
            if let last = deduped.last, last.ts == t {
                deduped[deduped.count - 1] = (t, item.phase)
            } else {
                deduped.append((t, item.phase))
            }
        }

        let bedStart = TimeInterval(bedTime)
        let wakeEnd = TimeInterval(wakeupTime)
        var spans: [ParsedSleepStageSpan] = []

        for idx in deduped.indices {
            let cur = deduped[idx]
            let rawStart = cur.ts
            let rawEnd = (idx + 1 < deduped.count) ? deduped[idx + 1].ts : wakeEnd
            let clampedStart = max(bedStart, rawStart)
            let clampedEnd = min(wakeEnd, rawEnd)
            guard clampedEnd > clampedStart else { continue }

            // 原始 phase 不在此处经 stageMapping 转换，保留 .sleepStagesRaw 供融合引擎单次映射
            spans.append(ParsedSleepStageSpan(
                start: clampedStart,
                end: clampedEnd,
                canonicalCode: cur.phase,
                rawStageCode: cur.phase,
                source: .sleepStagesRaw
            ))
        }

        let parsed = ParsedSleepStages(
            fileID: fileID,
            sleepDurationMin: Int(sleepDur),
            bedTime: bedTime,
            wakeupTime: wakeupTime,
            deepMinutes: max(0, Int(deepMin)),
            lightMinutes: max(0, Int(lightMin)),
            remMinutes: max(0, Int(remMin)),
            wakeMinutes: max(0, Int(wakeMin)),
            stageSpans: normalizeNonOverlappingSpans(spans),
            trailingTruncatedBytes: trailingBytes,
            isEmptyNoData: false
        )

        if trailingBytes > 0 {
            return .partial(
                .sleepStages(parsed),
                offset: truncOffset,
                reason: "SleepStages v2 尾部残留 \(trailingBytes)B 不足 5B 记录"
            )
        }
        return .success(.sleepStages(parsed))
    }

    // MARK: - 5. ManualSamples (`ACTIVITY / 0x06 / DETAILS`, v1 & v2)

    static func parseManualSamples(fileID: WatchFileID, padByte: UInt8, body: Data) -> ActivityParseResult {
        var cursor = BinaryCursor(body)

        switch fileID.version {
        case 1:
            guard padByte == 0 else {
                return .corrupted(fileID: fileID, offset: 7, reason: "ManualSamples v1 要求 pad == 0 (实际 0x\(String(format: "%02X", padByte)))")
            }
            // 对齐 Gadgetbridge ManualSamplesParser.decodeVersion1：兼容 0xFF 与 Redmi Watch 系列 0xE0 魔数头
            guard let marker = cursor.readU8() else {
                return .corrupted(fileID: fileID, offset: 8, reason: "ManualSamples v1 缺少魔数头")
            }
            guard marker == 0xFF || marker == 0xE0 else {
                return .corrupted(fileID: fileID, offset: 8, reason: String(format: "ManualSamples v1 非预期魔数头 0x%02X (期望 0xFF/0xE0)", marker))
            }
            if cursor.remaining == 0 {
                return .success(.manualSamples(ParsedManualSamples(fileID: fileID, samples: [], rejectedOutOfRangeCount: 0)))
            }
            guard cursor.remaining % 6 == 0 else {
                return .corrupted(fileID: fileID, offset: 9, reason: "ManualSamples v1 体长度非 6 字节倍数 (\(cursor.remaining)B)")
            }

            var samples: [ParsedManualSample] = []
            var rejectedCount = 0
            while cursor.remaining >= 6 {
                let recOffset = 8 + cursor.offset
                guard let ts = cursor.readU32LE(),
                      let rawType = cursor.readU8(),
                      let rawVal = cursor.readU8() else { break }

                let kind: ParsedManualSample.Kind
                let validRange: ClosedRange<UInt8>
                switch rawType {
                case 0x01:
                    kind = .heartRate
                    validRange = 10...250
                case 0x02:
                    kind = .spo2
                    validRange = 50...100
                case 0x03:
                    kind = .stress
                    validRange = 1...100
                default:
                    return .unsupportedVersion(
                        fileID: fileID,
                        detail: String(format: "ManualSamples v1 含未知类型 0x%02X (偏移 %d)", rawType, recOffset + 4)
                    )
                }

                if rawVal == 0 {
                    continue
                } else if validRange.contains(rawVal) {
                    samples.append(ParsedManualSample(timestamp: ts, kind: kind, value: Double(rawVal)))
                } else {
                    rejectedCount += 1
                }
            }
            return .success(.manualSamples(ParsedManualSamples(fileID: fileID, samples: samples, rejectedOutOfRangeCount: rejectedCount)))

        case 2:
            var samples: [ParsedManualSample] = []
            var rejectedCount = 0
            while cursor.remaining > 0 {
                let recOffset = 8 + cursor.offset
                guard let ts = cursor.readU32LE(), let rawType = cursor.readU8() else {
                    return .corrupted(fileID: fileID, offset: recOffset, reason: "ManualSamples v2 记录头截断")
                }

                switch rawType {
                case 0x11:
                    guard let v = cursor.readU8() else {
                        return .corrupted(fileID: fileID, offset: 8 + cursor.offset, reason: "ManualSamples v2 HR 截断")
                    }
                    if v == 0 {
                        continue // 测量中占位 0
                    } else if (10...250).contains(v) {
                        samples.append(.init(timestamp: ts, kind: .heartRate, value: Double(v)))
                    } else {
                        rejectedCount += 1
                    }

                case 0x12:
                    guard let v = cursor.readU8() else {
                        return .corrupted(fileID: fileID, offset: 8 + cursor.offset, reason: "ManualSamples v2 SpO2 截断")
                    }
                    if v == 0 {
                        continue
                    } else if (50...100).contains(v) {
                        samples.append(.init(timestamp: ts, kind: .spo2, value: Double(v)))
                    } else {
                        rejectedCount += 1
                    }

                case 0x13:
                    guard let v = cursor.readU8() else {
                        return .corrupted(fileID: fileID, offset: 8 + cursor.offset, reason: "ManualSamples v2 压力截断")
                    }
                    if v == 0 {
                        continue
                    } else if (1...100).contains(v) {
                        samples.append(.init(timestamp: ts, kind: .stress, value: Double(v)))
                    } else {
                        rejectedCount += 1
                    }

                case 0x44:
                    guard let rawTemp = cursor.readU32LE() else {
                        return .corrupted(fileID: fileID, offset: 8 + cursor.offset, reason: "ManualSamples v2 温度截断")
                    }
                    let tempHundredths = rawTemp & 0xFFFF
                    if tempHundredths == 0 {
                        continue
                    } else if (3000...4500).contains(tempHundredths) {
                        samples.append(.init(timestamp: ts, kind: .temperatureC, value: Double(tempHundredths) / 100.0))
                    } else {
                        rejectedCount += 1
                    }

                default:
                    // 未知协议扩展类型归类为 unsupportedVersion（而非文件损坏），因未知定长无法安全续读
                    return .unsupportedVersion(
                        fileID: fileID,
                        detail: String(format: "ManualSamples v2 含未知扩展类型 0x%02X (偏移 %d)", rawType, recOffset + 4)
                    )
                }
            }
            return .success(.manualSamples(ParsedManualSamples(
                fileID: fileID,
                samples: samples,
                rejectedOutOfRangeCount: rejectedCount
            )))

        default:
            return .unsupportedVersion(fileID: fileID, detail: "ManualSamples 不支持版本 v\(fileID.version)")
        }
    }

    // MARK: - Helpers

    static func validMSB(_ bitmap: [UInt8], index i: Int) -> Bool {
        let byteIdx = i / 8
        guard byteIdx >= 0, byteIdx < bitmap.count else { return false }
        let bitPos = 7 - (i % 8)
        return ((bitmap[byteIdx] >> bitPos) & 1) != 0
    }

    /// 对齐 ACTIVITY.md §6.3.2：优先按包类型规则解析，再以数量级兜底兼容不同固件版本
    static func normalizeSleepPacketTimestamp(_ rawTS: Int64, packetType: UInt8 = 0) -> TimeInterval {
        guard rawTS > 0 else { return 0 }
        switch packetType {
        case 16, 17:
            // 规范明确 16/17 为秒，若异常为毫秒/纳秒仍按数量级安全收敛
            if rawTS >= 1_000_000_000_000_000 { return Double(rawTS) / 1_000_000_000.0 }
            if rawTS >= 1_000_000_000_000 { return Double(rawTS) / 1_000.0 }
            return Double(rawTS)
        case 0, 9, 10:
            // 规范实测 0/9/10 为纳秒
            if rawTS >= 1_000_000_000_000_000 { return Double(rawTS) / 1_000_000_000.0 }
            if rawTS >= 1_000_000_000_000 { return Double(rawTS) / 1_000.0 }
            return Double(rawTS)
        default:
            // Type 1/2/3/101 等通常为毫秒，少量固件为秒或纳秒
            if rawTS >= 1_000_000_000_000_000 { return Double(rawTS) / 1_000_000_000.0 }
            if rawTS >= 1_000_000_000_000 { return Double(rawTS) / 1_000.0 }
            return Double(rawTS)
        }
    }

    /// 消除跨包或乱序产生的重叠分期区间，保证时间线严格单调不重叠
    static func normalizeNonOverlappingSpans(_ spans: [ParsedSleepStageSpan]) -> [ParsedSleepStageSpan] {
        let sorted = spans
            .filter { $0.end > $0.start }
            .sorted { lhs, rhs in
                if lhs.start != rhs.start { return lhs.start < rhs.start }
                return lhs.end < rhs.end
            }
        var out: [ParsedSleepStageSpan] = []
        out.reserveCapacity(sorted.count)
        for span in sorted {
            if let last = out.last {
                if span.start < last.end {
                    let clippedStart = last.end
                    if span.end > clippedStart {
                        out.append(ParsedSleepStageSpan(
                            start: clippedStart,
                            end: span.end,
                            canonicalCode: span.canonicalCode,
                            rawStageCode: span.rawStageCode,
                            source: span.source
                        ))
                    }
                    continue
                }
            }
            out.append(span)
        }
        return out
    }

    /// 对齐 ACTIVITY.md §8: type-17 原始分期 -> 标准化存储码
    static func mapType17RawStageToCanonical(_ raw: Int) -> Int {
        switch raw {
        case 0: return 5 // awake
        case 1: return 3 // light / core
        case 2: return 2 // deep
        case 3: return 4 // rem
        case 4: return 0 // not sleep
        default: return 1 // N/A
        }
    }
}
