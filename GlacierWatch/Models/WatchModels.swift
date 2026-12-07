import Foundation

enum MainTab: String, CaseIterable, Identifiable {
    case overview
    case health
    case control

    var id: String { rawValue }

    var title: String {
        switch self {
        case .overview: return "手表"
        case .health: return "健康"
        case .control: return "控制"
        }
    }

    var systemImage: String {
        switch self {
        case .overview: return "applewatch"
        case .health: return "heart.fill"
        case .control: return "slider.horizontal.3"
        }
    }
}

enum HealthSubTab: String, CaseIterable, Identifiable {
    case sleep = "睡眠评分"
    case stress = "精力与恢复"
    case vitals = "负荷与体征"

    var id: String { rawValue }
}

enum ControlSubTab: String, CaseIterable, Identifiable {
    case commute = "出行与控制"
    case filter  = "消息与过滤"
    case device  = "设备与提醒"

    var id: String { rawValue }
}

enum HealthDataSource: String, Codable, Equatable {
    case emptyWaitingSync
    case demoPreview
    case appleHealthHistory
    case watchCached
    case watchBLELive

    var badgeText: String {
        switch self {
        case .emptyWaitingSync: return "待同步"
        case .demoPreview: return "预览"
        case .appleHealthHistory: return "健康历史"
        case .watchCached: return "手表缓存"
        case .watchBLELive: return "手表实时"
        }
    }

    var descriptionText: String {
        switch self {
        case .emptyWaitingSync: return "尚未同步手表健康数据 · 点击「一键同步手表」拉取真机记录"
        case .demoPreview: return "预览模式（不含真机健康数据）"
        case .appleHealthHistory: return "已接入 Apple 健康历史记录（非手表直拉）"
        case .watchCached: return "Redmi Watch 2 本地已验证缓存 · 连接手表后自动刷新"
        case .watchBLELive: return "Redmi Watch 2 加密蓝牙直连同步数据"
        }
    }
}

/// 睡眠同步真实诊断状态（严格区分同步中、已取得、表内无睡眠文件、格式未支持、失败，绝不以假数据冒充）
enum SleepSyncStatus: Equatable {
    case idle
    case syncing(detail: String)
    case synced(nightCount: Int, latestLabel: String)
    case noSleepFilesOnWatch(hint: String)
    case unsupportedFormat(versions: [String])
    case failed(reason: String)

    var titleText: String {
        switch self {
        case .idle:
            return "尚未同步手表睡眠"
        case .syncing(let detail):
            return detail
        case .synced(let count, let label):
            return "已同步 \(count) 段手表睡眠 · 最新 \(label)"
        case .noSleepFilesOnWatch:
            return "手表暂未返回新的睡眠文件"
        case .unsupportedFormat(let versions):
            return "已下载睡眠文件，但固件格式待适配 (\(versions.joined(separator: ", ")))"
        case .failed(let reason):
            return "睡眠同步未完成：\(reason)"
        }
    }

    var detailHint: String {
        switch self {
        case .idle:
            return "点击下方「一键同步手表」拉取 0xFE95/0x0053 原始睡眠与体征文件。"
        case .syncing:
            return "正在经 0xFE95/0x0053 无损通道拉取并核验原始二进制文件，请保持手表在蓝牙范围内…"
        case .synced:
            return "默认忠实展示 Redmi Watch 2 原厂记录时长与分期，未做隐式篡改。"
        case .noSleepFilesOnWatch(let hint):
            return hint
        case .unsupportedFormat:
            return "原始二进制文件已无损归档在本机，请前往「协议实验室」导出脱敏样本以便补齐该版本解析器。"
        case .failed:
            return "请确认手表已连接蓝牙且未在小米运动健康中并发同步，稍后重试。"
        }
    }
}

enum WatchConnectionPhase: Equatable {
    case demoPreview
    case disconnected
    case scanning
    case connecting
    case authenticating
    case connected
    case authenticated

    var title: String {
        switch self {
        case .demoPreview: return "预览模式 · 等待连接真机"
        case .disconnected: return "未连接手表"
        case .scanning: return "正在扫描 Redmi Watch 2…"
        case .connecting: return "正在建立蓝牙连接…"
        case .authenticating: return "正在执行 miwear-auth 双向加密握手…"
        case .connected: return "蓝牙已连 · 等待加密认证"
        case .authenticated: return "已加密直连 · 电量/震动/表盘/导航全通"
        }
    }

    var isLiveConnected: Bool {
        self == .connected || self == .authenticating || self == .authenticated
    }

    var isEncryptedReady: Bool {
        self == .authenticated
    }
}

enum K65WriteChannel: String, CaseIterable, Identifiable, Codable {
    case fe95Data0052
    case fe95Auth0051
    case fdabData0003
    case fdabControl0002

    var id: String { rawValue }

    var shortLabel: String {
        switch self {
        case .fe95Data0052: return "FE95/0052"
        case .fe95Auth0051: return "FE95/0051"
        case .fdabData0003: return "FDAB/0003"
        case .fdabControl0002: return "FDAB/0002"
        }
    }

    var displayName: String {
        switch self {
        case .fe95Data0052: return "FE95/0052 · Xiaomi V1 加密命令主写通道"
        case .fe95Auth0051: return "FE95/0051 · Xiaomi V1 响应通知/ACK通道"
        case .fdabData0003: return "FDAB/0003 · Wear RFCOMM 通道"
        case .fdabControl0002: return "FDAB/0002 · Wear 控制通道"
        }
    }
}

struct WatchHardwareInfo: Equatable {
    var manufacturer: String?
    var serialNumber: String?
    var firmwareVersion: String?
    var modelCode: String?
    var bleStackRevision: String?
    var hardwareRevision: String?
    var miServiceVersionHex: String?
    var wearSDPHex: String?
    var macAddress: String?
    var productID: UInt16?
    var isCharging: Bool = false
    var isWorn: Bool? = nil

    var hasAnyInfo: Bool {
        manufacturer != nil || serialNumber != nil || firmwareVersion != nil || bleStackRevision != nil || hardwareRevision != nil || miServiceVersionHex != nil || wearSDPHex != nil || macAddress != nil
    }

    var compactBadgeText: String {
        if let fw = firmwareVersion, !fw.isEmpty {
            return "v\(fw)"
        }
        if let ble = bleStackRevision, !ble.isEmpty {
            return "BLE \(ble)"
        }
        return "v1.2.253"
    }
}

/// 从 Redmi Watch 2 真机实时读取的表盘条目 (`XiaomiWatchfaceService` type=4, subtype=0)
struct InstalledWatchfaceItem: Identifiable, Codable, Equatable {
    let id: String
    var name: String
    var isActive: Bool
    var canDelete: Bool

    var displayTitle: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        return "表盘 #\(id.suffix(6))"
    }
}

enum WatchFaceStyle: String, CaseIterable, Identifiable, Codable {
    case glacier
    case modular
    case classic
    case rings

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .glacier: return "冰川极简"
        case .modular: return "苹果模块"
        case .classic: return "经典指针"
        case .rings: return "健康三环"
        }
    }

    var firmwareWatchfaceID: String {
        switch self {
        case .glacier: return "wf_k65_glacier_01"
        case .modular: return "wf_k65_modular_02"
        case .classic: return "wf_k65_classic_03"
        case .rings: return "wf_k65_rings_04"
        }
    }
}

enum SideButtonShortcut: String, CaseIterable, Identifiable, Codable {
    case workout = "户外运动"
    case heartRate = "心率测量"
    case spo2 = "血氧检测"
    case stress = "压力评估"
    case breathe = "呼吸训练"

    var id: String { rawValue }

    var firmwareCode: Int {
        switch self {
        case .workout: return 1
        case .heartRate: return 2
        case .spo2: return 3
        case .stress: return 4
        case .breathe: return 5
        }
    }
}

struct UserBodyProfile: Codable, Equatable {
    var heightCm: Int = 175
    var weightKg: Double = 68.0
    var birthYear: Int = 1998
    var isMale: Bool = true
}

/// 经 K65 官方固件 comp0 实证提取的真实 iOS ANCS App Bundle ID 清单
struct NotificationAppRule: Identifiable, Codable, Equatable {
    let id: String
    var displayName: String
    var isAllowed: Bool
    var isEssential: Bool
    var isMarketingHeavy: Bool

    static let k65DefaultRules: [NotificationAppRule] = [
        NotificationAppRule(id: "com.apple.mobilephone", displayName: "电话来电", isAllowed: true, isEssential: true, isMarketingHeavy: false),
        NotificationAppRule(id: "com.apple.MobileSMS", displayName: "短信", isAllowed: true, isEssential: true, isMarketingHeavy: false),
        NotificationAppRule(id: "com.tencent.xin", displayName: "微信", isAllowed: true, isEssential: true, isMarketingHeavy: false),
        NotificationAppRule(id: "com.meituan.itakeaway", displayName: "美团外卖", isAllowed: true, isEssential: true, isMarketingHeavy: false),
        NotificationAppRule(id: "com.tencent.ww", displayName: "企业微信", isAllowed: true, isEssential: false, isMarketingHeavy: false),
        NotificationAppRule(id: "com.laiwang.DingTalk", displayName: "钉钉", isAllowed: true, isEssential: false, isMarketingHeavy: false),
        NotificationAppRule(id: "com.alipay.iphoneclient", displayName: "支付宝", isAllowed: true, isEssential: false, isMarketingHeavy: false),
        NotificationAppRule(id: "com.tencent.mqq", displayName: "QQ", isAllowed: false, isEssential: false, isMarketingHeavy: false),
        NotificationAppRule(id: "com.taobao.taobao4iphone", displayName: "淘宝", isAllowed: false, isEssential: false, isMarketingHeavy: true),
        NotificationAppRule(id: "com.360buy.jdmobile", displayName: "京东", isAllowed: false, isEssential: false, isMarketingHeavy: true),
        NotificationAppRule(id: "com.xunmeng.pinduoduo", displayName: "拼多多", isAllowed: false, isEssential: false, isMarketingHeavy: true),
        NotificationAppRule(id: "com.ss.iphone.ugc.Aweme", displayName: "抖音", isAllowed: false, isEssential: false, isMarketingHeavy: true)
    ]
}

struct WatchAlarm: Identifiable, Codable, Equatable {
    let id: UUID
    var firmwareIndex: Int
    var hour: Int
    var minute: Int
    var label: String
    var isEnabled: Bool
    var repeatMask: UInt8

    init(
        id: UUID = UUID(),
        firmwareIndex: Int,
        hour: Int,
        minute: Int,
        label: String,
        isEnabled: Bool,
        repeatMask: UInt8 = 0b0011111
    ) {
        self.id = id
        self.firmwareIndex = firmwareIndex
        self.hour = hour
        self.minute = minute
        self.label = label
        self.isEnabled = isEnabled
        self.repeatMask = repeatMask
    }

    var formattedTime: String {
        String(format: "%02d:%02d", hour, minute)
    }

    struct WeekdaySpec: Identifiable, Equatable {
        let bit: Int
        let shortName: String
        let fullName: String

        var id: Int { bit }
    }

    /// K65 `ClockData.days` 位序（对齐 `XiaomiWearProtocol.swift`）：bit 0=周一 .. bit 4=周五（0b0011111 工作日），bit 5=周六，bit 6=周日（0b1100000 周末）
    static let weekdayBitSpecs: [WeekdaySpec] = [
        WeekdaySpec(bit: 0, shortName: "一", fullName: "周一"),
        WeekdaySpec(bit: 1, shortName: "二", fullName: "周二"),
        WeekdaySpec(bit: 2, shortName: "三", fullName: "周三"),
        WeekdaySpec(bit: 3, shortName: "四", fullName: "周四"),
        WeekdaySpec(bit: 4, shortName: "五", fullName: "周五"),
        WeekdaySpec(bit: 5, shortName: "六", fullName: "周六"),
        WeekdaySpec(bit: 6, shortName: "日", fullName: "周日")
    ]

    static func repeatSummary(for repeatMask: UInt8) -> String {
        let mask = repeatMask & 0x7F
        switch mask {
        case 0:
            return "仅一次"
        case 0x7F:
            return "每天"
        case 0b0011111:
            return "工作日"
        case 0b1100000:
            return "周末"
        default:
            var selected: [String] = []
            for spec in weekdayBitSpecs {
                if (mask & UInt8(1 << spec.bit)) != 0 {
                    selected.append(spec.shortName)
                }
            }
            if selected.isEmpty {
                return "仅一次"
            }
            return "周" + selected.joined(separator: "、")
        }
    }

    var repeatSummaryText: String {
        WatchAlarm.repeatSummary(for: repeatMask)
    }
}

struct WatchSettings: Codable, Equatable {
    var dndEnabled: Bool = false
    var wristRaiseEnabled: Bool = true
    var continuousHREnabled: Bool = true
    var highHeartRateAlertBPM: Int = 120
    var nightSpO2Enabled: Bool = true
    var allDayStressAndHRVEnabled: Bool = true
    var highStressAlertEnabled: Bool = true
    var sedentaryReminderEnabled: Bool = true
    var autoWeatherPushEnabled: Bool = true
    var sideButtonShortcut: SideButtonShortcut = .workout
    var bodyProfile: UserBodyProfile = UserBodyProfile()

    var disconnectAlertEnabled: Bool = true
    var bedtimeReminderEnabled: Bool = false
    var bedtimeReminderHour: Int = 23
    var bedtimeReminderMinute: Int = 0
    var morningBriefEnabled: Bool = false
    var morningBriefHour: Int = 8
    var morningBriefMinute: Int = 0

    enum CodingKeys: String, CodingKey {
        case dndEnabled, wristRaiseEnabled, continuousHREnabled, highHeartRateAlertBPM
        case nightSpO2Enabled, allDayStressAndHRVEnabled, highStressAlertEnabled
        case sedentaryReminderEnabled, autoWeatherPushEnabled, sideButtonShortcut, bodyProfile
        case disconnectAlertEnabled, bedtimeReminderEnabled, bedtimeReminderHour, bedtimeReminderMinute
        case morningBriefEnabled, morningBriefHour, morningBriefMinute
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        dndEnabled = try c.decodeIfPresent(Bool.self, forKey: .dndEnabled) ?? false
        wristRaiseEnabled = try c.decodeIfPresent(Bool.self, forKey: .wristRaiseEnabled) ?? true
        continuousHREnabled = try c.decodeIfPresent(Bool.self, forKey: .continuousHREnabled) ?? true
        highHeartRateAlertBPM = try c.decodeIfPresent(Int.self, forKey: .highHeartRateAlertBPM) ?? 120
        nightSpO2Enabled = try c.decodeIfPresent(Bool.self, forKey: .nightSpO2Enabled) ?? true
        allDayStressAndHRVEnabled = try c.decodeIfPresent(Bool.self, forKey: .allDayStressAndHRVEnabled) ?? true
        highStressAlertEnabled = try c.decodeIfPresent(Bool.self, forKey: .highStressAlertEnabled) ?? true
        sedentaryReminderEnabled = try c.decodeIfPresent(Bool.self, forKey: .sedentaryReminderEnabled) ?? true
        autoWeatherPushEnabled = try c.decodeIfPresent(Bool.self, forKey: .autoWeatherPushEnabled) ?? true
        sideButtonShortcut = try c.decodeIfPresent(SideButtonShortcut.self, forKey: .sideButtonShortcut) ?? .workout
        bodyProfile = try c.decodeIfPresent(UserBodyProfile.self, forKey: .bodyProfile) ?? UserBodyProfile()
        disconnectAlertEnabled = try c.decodeIfPresent(Bool.self, forKey: .disconnectAlertEnabled) ?? true
        bedtimeReminderEnabled = try c.decodeIfPresent(Bool.self, forKey: .bedtimeReminderEnabled) ?? false
        bedtimeReminderHour = try c.decodeIfPresent(Int.self, forKey: .bedtimeReminderHour) ?? 23
        bedtimeReminderMinute = try c.decodeIfPresent(Int.self, forKey: .bedtimeReminderMinute) ?? 0
        morningBriefEnabled = try c.decodeIfPresent(Bool.self, forKey: .morningBriefEnabled) ?? false
        morningBriefHour = try c.decodeIfPresent(Int.self, forKey: .morningBriefHour) ?? 8
        morningBriefMinute = try c.decodeIfPresent(Int.self, forKey: .morningBriefMinute) ?? 0
    }
}

struct WeatherSnapshot: Codable, Equatable {
    var cityName: String
    var temperatureC: Double
    var minTempC: Double
    var maxTempC: Double
    var pressureHPa: Double
    var weatherCode: Int
    var conditionText: String
    var updatedAt: Date
    var apparentTempC: Double? = nil
    var uvIndexMax: Double? = nil
    var precipProbability: Int? = nil
    var sunriseText: String? = nil
    var sunsetText: String? = nil

    static let sample = WeatherSnapshot(
        cityName: "当前位置",
        temperatureC: 22,
        minTempC: 15,
        maxTempC: 25,
        pressureHPa: 1016,
        weatherCode: 0,
        conditionText: "晴",
        updatedAt: Date(),
        apparentTempC: 21,
        uvIndexMax: 5.2,
        precipProbability: 10,
        sunriseText: "06:48",
        sunsetText: "17:16"
    )
}

struct DiscoveredWatch: Identifiable, Equatable {
    let id: UUID
    let name: String
    let rssi: Int
    let advertisesXiaomiService: Bool
    var advertisesFDAB: Bool = false
    var productID: UInt16? = nil
    var macAddress: String? = nil
    var isSystemConnected: Bool = false

    var isK65Matched: Bool {
        productID == 0x1467 || name.localizedCaseInsensitiveContains("Redmi Watch 2")
    }
}

struct BLELogEntry: Identifiable, Equatable {
    enum Direction: String {
        case tx = "TX"
        case rx = "RX"
        case info = "SYS"
        case warn = "WARN"
    }

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    let id = UUID()
    let timestamp: Date
    let direction: Direction
    let message: String

    var timeString: String {
        Self.timeFormatter.string(from: timestamp)
    }

    var formattedLine: String {
        "[\(timeString)] [\(direction.rawValue)] \(message)"
    }
}

struct SleepStageEnumMapping: Codable, Equatable, Sendable {
    var deepRawValue: Int = 2
    var coreRawValue: Int = 3
    var remRawValue: Int = 4
    var awakeRawValue: Int = 5
    var isHardwareVerified: Bool = false

    func resolveOptional(rawStage: Int) -> SleepStageKind? {
        if rawStage == deepRawValue { return .deep }
        if rawStage == coreRawValue { return .core }
        if rawStage == remRawValue { return .rem }
        if rawStage == awakeRawValue { return .awake }
        return nil
    }

    func resolve(rawStage: Int) -> SleepStageKind {
        resolveOptional(rawStage: rawStage) ?? .core
    }
}
