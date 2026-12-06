import Foundation

/// Xiaomi Wear 7 字节活动/运动文件标识 (`XiaomiActivityFileId`)
/// 字节布局：
/// - `0..3`: `ts` (u32 LE, UTC Unix 秒)
/// - `4`:    `tz` (i8, 15 分钟为单位，例如 UTC+8 = +32, UTC-3 = -12)
/// - `5`:    `version` (u8, 解析器版本号)
/// - `6`:    `flags` = `(category << 7) | (subtype << 2) | detailType`
struct WatchFileID: Hashable, Comparable, Codable, Sendable, CustomStringConvertible {
    enum Category: UInt8, Codable, Equatable, Sendable {
        case activity = 0
        case sports = 1

        var label: String {
            switch self {
            case .activity: return "ACTIVITY"
            case .sports: return "SPORTS"
            }
        }
    }

    enum DetailType: UInt8, Codable, Equatable, Sendable {
        case details = 0
        case summary = 1
        case gpsTrack = 2
        case unknown = 3

        /// 严格对齐 Gadgetbridge 拉取优先级：SUMMARY(0) -> DETAILS(1) -> GPS(2) -> OTHER(3)
        var fetchOrder: Int {
            switch self {
            case .summary: return 0
            case .details: return 1
            case .gpsTrack: return 2
            case .unknown: return 3
            }
        }

        var label: String {
            switch self {
            case .details: return "DETAILS"
            case .summary: return "SUMMARY"
            case .gpsTrack: return "GPS"
            case .unknown: return "UNKNOWN"
            }
        }
    }

    enum ActivitySubtype {
        static let daily: UInt8 = 0x00
        static let sleepStages: UInt8 = 0x03
        static let manualSamples: UInt8 = 0x06
        static let sleep: UInt8 = 0x08
    }

    let rawData: Data
    let timestamp: UInt32
    let timezoneQuarterHours: Int8
    let version: UInt8
    let category: Category
    let subtype: UInt8
    let detailType: DetailType

    init?(rawData: Data) {
        guard rawData.count == 7 else { return nil }
        let b = [UInt8](rawData)
        let ts = UInt32(b[0])
            | (UInt32(b[1]) << 8)
            | (UInt32(b[2]) << 16)
            | (UInt32(b[3]) << 24)
        let tz = Int8(bitPattern: b[4])
        let ver = b[5]
        let flags = b[6]

        let cat = Category(rawValue: (flags >> 7) & 0x01) ?? .activity
        let sub = (flags & 0x7F) >> 2
        let det = DetailType(rawValue: flags & 0x03) ?? .unknown

        self.rawData = Data(b)
        self.timestamp = ts
        self.timezoneQuarterHours = tz
        self.version = ver
        self.category = cat
        self.subtype = sub
        self.detailType = det
    }

    init(
        timestamp: UInt32,
        timezoneQuarterHours: Int8,
        version: UInt8,
        category: Category,
        subtype: UInt8,
        detailType: DetailType
    ) {
        let maskedSub = subtype & 0x1F
        let flags: UInt8 = ((category.rawValue & 0x01) << 7)
            | (maskedSub << 2)
            | (detailType.rawValue & 0x03)

        var bytes = [UInt8](repeating: 0, count: 7)
        bytes[0] = UInt8(timestamp & 0xFF)
        bytes[1] = UInt8((timestamp >> 8) & 0xFF)
        bytes[2] = UInt8((timestamp >> 16) & 0xFF)
        bytes[3] = UInt8((timestamp >> 24) & 0xFF)
        bytes[4] = UInt8(bitPattern: timezoneQuarterHours)
        bytes[5] = version
        bytes[6] = flags

        self.rawData = Data(bytes)
        self.timestamp = timestamp
        self.timezoneQuarterHours = timezoneQuarterHours
        self.version = version
        self.category = category
        self.subtype = maskedSub
        self.detailType = detailType
    }

    /// `ts == 0 && version == 0` 为手表占位空项，必须跳过
    var isPlaceholder: Bool {
        timestamp == 0 && version == 0
    }

    var date: Date {
        Date(timeIntervalSince1970: TimeInterval(timestamp))
    }

    var timezoneOffsetSeconds: Int {
        Int(timezoneQuarterHours) * 900
    }

    var hexString: String {
        rawData.map { String(format: "%02X", $0) }.joined()
    }

    var isDailyDetails: Bool {
        category == .activity && subtype == ActivitySubtype.daily && detailType == .details
    }

    var isDailySummary: Bool {
        category == .activity && subtype == ActivitySubtype.daily && detailType == .summary
    }

    var isSleepDetails: Bool {
        category == .activity && subtype == ActivitySubtype.sleep
    }

    var isSleepStages: Bool {
        category == .activity && subtype == ActivitySubtype.sleepStages && detailType == .details
    }

    var isManualSamples: Bool {
        category == .activity && subtype == ActivitySubtype.manualSamples && detailType == .details
    }

    var humanLabel: String {
        switch category {
        case .activity:
            switch (subtype, detailType) {
            case (ActivitySubtype.daily, .details):
                return "每日分钟明细 v\(version)"
            case (ActivitySubtype.daily, .summary):
                return "每日汇总 v\(version)"
            case (ActivitySubtype.sleep, _):
                return "睡眠详单(\(detailType.label)) v\(version)"
            case (ActivitySubtype.sleepStages, .details):
                return "睡眠分期 v\(version)"
            case (ActivitySubtype.manualSamples, .details):
                return "手动测量 v\(version)"
            default:
                return String(format: "活动(0x%02X/%@) v%d", subtype, detailType.label, version)
            }
        case .sports:
            return String(format: "运动(0x%02X/%@) v%d", subtype, detailType.label, version)
        }
    }

    var description: String {
        "\(hexString) [\(humanLabel) ts=\(timestamp) tz=\(timezoneQuarterHours)]"
    }

    static func < (lhs: WatchFileID, rhs: WatchFileID) -> Bool {
        if lhs.timestamp != rhs.timestamp { return lhs.timestamp < rhs.timestamp }
        if lhs.timezoneQuarterHours != rhs.timezoneQuarterHours { return lhs.timezoneQuarterHours < rhs.timezoneQuarterHours }
        if lhs.category.rawValue != rhs.category.rawValue { return lhs.category.rawValue < rhs.category.rawValue }
        if lhs.subtype != rhs.subtype { return lhs.subtype < rhs.subtype }
        if lhs.detailType.fetchOrder != rhs.detailType.fetchOrder { return lhs.detailType.fetchOrder < rhs.detailType.fetchOrder }
        return lhs.version < rhs.version
    }

    enum ListParseResult: Equatable {
        case valid([WatchFileID])
        case malformedLength(Int)
    }

    /// 从 `(8,1)` / `(8,2)` 返回的 `health.f2` 原始字节流解析 N×7B 文件列表，区分合法空列表与畸形长度
    static func parseListChecked(from data: Data) -> ListParseResult {
        let bytes = [UInt8](data)
        if bytes.isEmpty { return .valid([]) }
        guard bytes.count % 7 == 0 else { return .malformedLength(bytes.count) }
        var seen = Set<Data>()
        var result: [WatchFileID] = []
        let count = bytes.count / 7
        result.reserveCapacity(count)

        for idx in 0..<count {
            let start = idx * 7
            let slice = Data(bytes[start..<(start + 7)])
            guard let fid = WatchFileID(rawData: slice), !fid.isPlaceholder else { continue }
            if seen.insert(fid.rawData).inserted {
                result.append(fid)
            }
        }
        return .valid(result)
    }

    /// 兼容快捷入口：长度非 7 倍数返回空数组
    static func parseList(from data: Data) -> [WatchFileID] {
        switch parseListChecked(from: data) {
        case .valid(let ids): return ids
        case .malformedLength: return []
        }
    }
}
