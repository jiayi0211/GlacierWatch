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

enum HealthDataSource: Equatable {
    case demoPreview
    case appleHealthHistory
    case watchBLELive

    var badgeText: String {
        switch self {
        case .demoPreview: return "预览"
        case .appleHealthHistory: return "健康实测"
        case .watchBLELive: return "手表直连"
        }
    }

    var descriptionText: String {
        switch self {
        case .demoPreview: return "本地预览数据 · 点右上角可读取 Apple 健康实测"
        case .appleHealthHistory: return "已接入 Apple 健康真实历史（驱动身体电量与负荷）"
        case .watchBLELive: return "Redmi Watch 2 蓝牙直连实时数据"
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

    var title: String {
        switch self {
        case .demoPreview: return "预览模式 · 等待连接真机"
        case .disconnected: return "未连接手表"
        case .scanning: return "正在扫描 Redmi Watch 2…"
        case .connecting: return "正在建立蓝牙连接…"
        case .authenticating: return "正在执行 miwear-auth 握手…"
        case .connected: return "已连接 · ANCS / AMS 就绪"
        }
    }

    var isLiveConnected: Bool { self == .connected || self == .authenticating }
}

enum K65WriteChannel: String, CaseIterable, Identifiable, Codable {
    case fdabData0003
    case fdabControl0002
    case fe95Auth0051
    case fe95Data0052

    var id: String { rawValue }

    var shortLabel: String {
        switch self {
        case .fdabData0003: return "FDAB/0003"
        case .fdabControl0002: return "FDAB/0002"
        case .fe95Auth0051: return "FE95/0051"
        case .fe95Data0052: return "FE95/0052"
        }
    }

    var displayName: String {
        switch self {
        case .fdabData0003: return "FDAB/0003 · Wear RFCOMM 主通道"
        case .fdabControl0002: return "FDAB/0002 · Wear 控制/握手"
        case .fe95Auth0051: return "FE95/0051 · Mi 控制/认证"
        case .fe95Data0052: return "FE95/0052 · Mi 数据通道"
        }
    }
}

struct WatchHardwareInfo: Equatable {
    var manufacturer: String?
    var serialNumber: String?
    var bleStackRevision: String?
    var hardwareRevision: String?
    var miServiceVersionHex: String?
    var wearSDPHex: String?
    var macAddress: String?
    var productID: UInt16?

    var hasAnyInfo: Bool {
        manufacturer != nil || serialNumber != nil || bleStackRevision != nil || hardwareRevision != nil || miServiceVersionHex != nil || wearSDPHex != nil || macAddress != nil
    }

    var compactBadgeText: String {
        if let ble = bleStackRevision, !ble.isEmpty {
            return "BLE \(ble)"
        }
        return "v1.2.253"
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
    let id: String // Real iOS Bundle ID matched by K65 ANCS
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

    // 智能本地提醒（经 iOS ANCS 震动手表）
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

/// T-01 真机校准用：K65 表内 sleep_stage 整数 -> 规范睡眠分期动态映射表
struct SleepStageEnumMapping: Codable, Equatable {
    var deepRawValue: Int = 2
    var coreRawValue: Int = 3
    var remRawValue: Int = 4
    var awakeRawValue: Int = 5
    var isHardwareVerified: Bool = false

    func resolve(rawStage: Int) -> SleepStageKind {
        if rawStage == deepRawValue { return .deep }
        if rawStage == coreRawValue { return .core }
        if rawStage == remRawValue { return .rem }
        if rawStage == awakeRawValue { return .awake }
        return .core
    }
}
