import Foundation
import CoreBluetooth

/// Redmi Watch 2 (midr.watch.k65 v1.2.253) BLE 协议常量与 WearPacket 组帧层
/// 真机 GATT 实证清单（2026-12-06 Windows 只读实测 + comp0 静态分析）：
/// - 广播包 ServiceUUIDs 为空 []，标识位于 ServiceData[0xFE95] (ProductID=0x1467 LE) 与 ServiceData[0xFDAB] (0102)
/// - 全部 6 个 GATT 服务均使用蓝牙 SIG 标准 Base UUID（无自定义 128-bit Base UUID）
/// - 0xFDAB (Xiaomi Wear): 0001(SDP read), 0002(控制/握手 write-without-response+notify), 0003(RFCOMM Protobuf 主通道)
/// - 0xFE95 (MiBeacon/Auth): 0050(版本 read), 0051~0059(均仅支持 write-without-response+notify)
/// - 0x180A (Device Info): 2A29 厂商 / 2A25 SN(需20B ASCII截断防SRAM栈残留) / 2A26 BLE栈2.5.1 / 2A27 HW1.0.0；无 0x180F 电量服务
/// - 原生 iOS ANCS (7905F431-B5CE-4E99-A40F-4B1E122D00D0) & AMS (89D3502B-0F36-433A-8EF4-C502AD55F8DC)
enum K65UUID {
    static let productID: UInt16 = 0x1467

    static let deviceInfoService = CBUUID(string: "180A")
    static let xiaomiService     = CBUUID(string: "FE95")
    static let vendor70maiService = CBUUID(string: "3802")
    static let xiaomiWearService = CBUUID(string: "FDAB")

    // 0xFDAB — Xiaomi Wear Service (SIG Base UUID)
    static let wearSDP     = CBUUID(string: "00000001-0000-1000-8000-00805F9B34FB")
    static let wearControl = CBUUID(string: "00000002-0000-1000-8000-00805F9B34FB")
    static let wearData    = CBUUID(string: "00000003-0000-1000-8000-00805F9B34FB")

    // 0xFE95 — Xiaomi MiBeacon / Auth Service (SIG Base UUID)
    static let miVersion       = CBUUID(string: "00000050-0000-1000-8000-00805F9B34FB")
    static let miWearAuthSIG   = CBUUID(string: "00000051-0000-1000-8000-00805F9B34FB")
    static let miWearDataSIG   = CBUUID(string: "00000052-0000-1000-8000-00805F9B34FB")

    // 0x180A — Standard Device Information
    static let devInfoManufacturer = CBUUID(string: "2A29")
    static let devInfoSerialNumber = CBUUID(string: "2A25")
    static let devInfoFirmwareRev  = CBUUID(string: "2A26")
    static let devInfoHardwareRev  = CBUUID(string: "2A27")
    static let devInfoSoftwareRev  = CBUUID(string: "2A28") // K65 实测为未初始化栈残留，禁止解析

    static let appleANCS = CBUUID(string: "7905F431-B5CE-4E99-A40F-4B1E122D00D0")
    static let appleAMS  = CBUUID(string: "89D3502B-0F36-433A-8EF4-C502AD55F8DC")
}

enum WearPacketType: UInt64 {
    case account = 1
    case system = 2
    case watchFace = 4
    case notification = 7
    case fitness = 8
    case weather = 10
    case clock = 12
    case calendar = 14
    case media = 18
}

struct K65CommandFrame {
    let summary: String
    let firmwareSymbol: String
    let payload: Data
}

enum XiaomiWearProtocol {
    static func wrapWearPacket(type: WearPacketType, commandID: UInt64, bodyBuilder: (inout ProtobufWriter) -> Void) -> Data {
        var writer = ProtobufWriter()
        writer.writeVarint(field: 1, value: type.rawValue)
        writer.writeVarint(field: 2, value: commandID)
        writer.writeMessage(field: 3, build: bodyBuilder)
        return writer.data
    }

    static func buildAuthVerify(authKey: Data, phoneNonce: Data) -> K65CommandFrame {
        let mac = XiaomiCrypto.hmacSHA256(key: authKey, message: phoneNonce)
        let payload = wrapWearPacket(type: .account, commandID: 1) { w in
            w.writeBytes(field: 1, value: phoneNonce)
            w.writeBytes(field: 2, value: mac)
        }
        return K65CommandFrame(summary: "miwear-auth 挑战握手 (\(payload.count)B)", firmwareSymbol: "account_auth_verify_process", payload: payload)
    }

    static func buildDeviceStatusQuery() -> K65CommandFrame {
        let payload = wrapWearPacket(type: .system, commandID: 2) { $0.writeBool(field: 1, value: true) }
        return K65CommandFrame(summary: "查询设备电量与固件状态", firmwareSymbol: "bleapi_system_device_status_response", payload: payload)
    }

    static func buildFindWatch(ring: Bool = true) -> K65CommandFrame {
        let payload = wrapWearPacket(type: .system, commandID: 12) { $0.writeBool(field: 1, value: ring) }
        return K65CommandFrame(summary: ring ? "触发找手表响铃震动" : "停止找手表", firmwareSymbol: "bleapi_system_find_phone", payload: payload)
    }

    static func buildQuietMode(enabled: Bool) -> K65CommandFrame {
        let payload = wrapWearPacket(type: .system, commandID: 16) { $0.writeBool(field: 1, value: enabled) }
        return K65CommandFrame(summary: "勿扰模式 -> \(enabled ? "开" : "关")", firmwareSymbol: "bleapi_system_get_quiet_mode_response", payload: payload)
    }

    static func buildWristScreen(enabled: Bool) -> K65CommandFrame {
        let payload = wrapWearPacket(type: .system, commandID: 18) { w in
            w.writeBool(field: 1, value: enabled)
            w.writeInt(field: 2, value: 7 * 60)
            w.writeInt(field: 3, value: 23 * 60)
        }
        return K65CommandFrame(summary: "抬腕亮屏 -> \(enabled ? "开" : "关")", firmwareSymbol: "bleapi_system_set_wrist_screen_response", payload: payload)
    }

    static func buildSideButtonShortcut(_ shortcut: SideButtonShortcut) -> K65CommandFrame {
        let payload = wrapWearPacket(type: .system, commandID: 20) { w in
            w.writeInt(field: 1, value: shortcut.firmwareCode)
        }
        return K65CommandFrame(summary: "侧键快捷功能 -> \(shortcut.rawValue)", firmwareSymbol: "ds_set_down_button", payload: payload)
    }

    static func buildRemoteCameraTrigger() -> K65CommandFrame {
        let payload = wrapWearPacket(type: .system, commandID: 24) { $0.writeInt(field: 1, value: 1) }
        return K65CommandFrame(summary: "下发遥控拍照快门状态", firmwareSymbol: "bleapi_misc_take_photo", payload: payload)
    }

    static func buildSetWatchFace(_ style: WatchFaceStyle) -> K65CommandFrame {
        let payload = wrapWearPacket(type: .watchFace, commandID: 2) { $0.writeString(field: 1, value: style.firmwareWatchfaceID) }
        return K65CommandFrame(summary: "切换表盘 -> \(style.displayName)", firmwareSymbol: "bleapi_watchface_set_watch_face_result", payload: payload)
    }

    /// 实证指令：按真实 iOS Bundle ID 下发手表 ANCS 通知放行/拦截状态
    static func buildNotificationAppFilter(bundleID: String, allowed: Bool) -> K65CommandFrame {
        let payload = wrapWearPacket(type: .notification, commandID: 3) { w in
            w.writeString(field: 1, value: bundleID)
            w.writeBool(field: 2, value: allowed)
        }
        return K65CommandFrame(summary: "ANCS 消息过滤 \(bundleID) -> \(allowed ? "放行" : "屏蔽")", firmwareSymbol: "bleapi_notification_set_app", payload: payload)
    }

    static func buildWeatherPush(_ weather: WeatherSnapshot) -> K65CommandFrame {
        let payload = wrapWearPacket(type: .weather, commandID: 1) { w in
            w.writeString(field: 1, value: weather.cityName)
            w.writeInt(field: 2, value: Int(weather.temperatureC.rounded()))
            w.writeInt(field: 3, value: Int(weather.minTempC.rounded()))
            w.writeInt(field: 4, value: Int(weather.maxTempC.rounded()))
            w.writeInt(field: 5, value: weather.weatherCode)
            w.writeFloat(field: 6, value: Float(weather.pressureHPa))
        }
        return K65CommandFrame(summary: "推送天气 \(weather.cityName) \(Int(weather.temperatureC.rounded()))°C", firmwareSymbol: "bleapi_weather_request_direct", payload: payload)
    }

    static func buildAlarmUpdate(_ alarm: WatchAlarm) -> K65CommandFrame {
        let payload = wrapWearPacket(type: .clock, commandID: 2) { w in
            w.writeInt(field: 1, value: alarm.firmwareIndex)
            w.writeInt(field: 2, value: alarm.hour)
            w.writeInt(field: 3, value: alarm.minute)
            w.writeBool(field: 4, value: alarm.isEnabled)
            w.writeInt(field: 5, value: Int(alarm.repeatMask))
            w.writeString(field: 6, value: alarm.label)
        }
        return K65CommandFrame(summary: "同步闹钟 #\(alarm.firmwareIndex) \(alarm.formattedTime)", firmwareSymbol: "bleapi_clock_phone_alarm_operation", payload: payload)
    }

    static func buildHealthMonitorSync(settings: WatchSettings) -> K65CommandFrame {
        let payload = wrapWearPacket(type: .fitness, commandID: 4) { w in
            w.writeBool(field: 1, value: settings.continuousHREnabled)
            w.writeInt(field: 2, value: settings.highHeartRateAlertBPM)
            w.writeBool(field: 3, value: settings.nightSpO2Enabled)
            w.writeBool(field: 4, value: settings.allDayStressAndHRVEnabled)
            w.writeBool(field: 5, value: settings.highStressAlertEnabled)
            w.writeBool(field: 6, value: settings.sedentaryReminderEnabled)
        }
        return K65CommandFrame(
            summary: "下发监测开关 (HR=\(settings.continuousHREnabled ? 1 : 0)/预警\(settings.highHeartRateAlertBPM), 血氧=\(settings.nightSpO2Enabled ? 1 : 0), 压力HRV=\(settings.allDayStressAndHRVEnabled ? 1 : 0))",
            firmwareSymbol: "bleapi_fitness_set_heart_rate / bood_oxygen / pressure / sedentary",
            payload: payload
        )
    }

    static func buildUserProfileSync(_ profile: UserBodyProfile) -> K65CommandFrame {
        let payload = wrapWearPacket(type: .fitness, commandID: 8) { w in
            w.writeInt(field: 1, value: profile.heightCm)
            w.writeFloat(field: 2, value: Float(profile.weightKg))
            w.writeInt(field: 3, value: profile.birthYear)
            w.writeInt(field: 4, value: profile.isMale ? 1 : 2)
        }
        return K65CommandFrame(summary: "同步体能档案 \(profile.heightCm)cm / \(String(format: "%.1f", profile.weightKg))kg（校准 VO2max）", firmwareSymbol: "bleapi_fitness_set_user_profile", payload: payload)
    }

    static func buildCalendarSync(events: [CalendarEventItem]) -> K65CommandFrame {
        let payload = wrapWearPacket(type: .calendar, commandID: 1) { w in
            w.writeInt(field: 1, value: events.count)
            for ev in events.prefix(8) {
                w.writeMessage(field: 2) { item in
                    item.writeString(field: 1, value: String(ev.title.prefix(40)))
                    item.writeInt(field: 2, value: Int(ev.startDate.timeIntervalSince1970))
                    item.writeInt(field: 3, value: Int(ev.endDate.timeIntervalSince1970))
                    if let loc = ev.location, !loc.isEmpty {
                        item.writeString(field: 4, value: String(loc.prefix(32)))
                    }
                }
            }
        }
        return K65CommandFrame(summary: "推送 \(events.count) 条真实系统日历日程", firmwareSymbol: "bleapi_calendar_request_direct", payload: payload)
    }

    static func buildCalendarSync(eventCount: Int = 3) -> K65CommandFrame {
        let payload = wrapWearPacket(type: .calendar, commandID: 1) { w in
            w.writeInt(field: 1, value: eventCount)
            w.writeInt(field: 2, value: Int(Date().timeIntervalSince1970))
        }
        return K65CommandFrame(summary: "推送近期 \(eventCount) 条日历日程", firmwareSymbol: "bleapi_calendar_request_direct", payload: payload)
    }

    static func buildFitnessSyncRequest() -> K65CommandFrame {
        let payload = wrapWearPacket(type: .fitness, commandID: 1) { w in
            w.writeInt(field: 1, value: Int(Date().timeIntervalSince1970))
        }
        return K65CommandFrame(summary: "请求今日睡眠、压力、HRV、血氧与运动索引", firmwareSymbol: "bleapi_fitness_today_fitness_ids", payload: payload)
    }

    /// 解析 K65 广播 ServiceData[0xFE95] MiBeacon 帧（实证：10 59 67 14 27 b8 1c 39 f3 27 44）
    static func parseMiBeaconFE95(_ data: Data) -> (productID: UInt16?, macAddress: String?) {
        let bytes = Array(data)
        guard bytes.count >= 4 else { return (nil, nil) }
        let frameCtrl = UInt16(bytes[0]) | (UInt16(bytes[1]) << 8)
        let pid = UInt16(bytes[2]) | (UInt16(bytes[3]) << 8)
        var mac: String? = nil
        let hasMAC = (frameCtrl & 0x0010) != 0
        if hasMAC && bytes.count >= 11 {
            let macBytes = bytes[5..<11].reversed()
            mac = macBytes.map { String(format: "%02X", $0) }.joined(separator: ":")
        }
        return (pid, mac)
    }

    /// 过滤 0x180A/0x2A25 SN 尾部 Apollo3 SRAM (0x100be8f4) + FreeRTOS 0xA5 栈泄漏字节
    static func sanitizeDeviceInfoString(_ data: Data, maxLength: Int = 32) -> String {
        var cleanBytes: [UInt8] = []
        cleanBytes.reserveCapacity(min(data.count, maxLength))
        for b in data {
            if cleanBytes.count >= maxLength { break }
            if b < 0x20 || b > 0x7E { break }
            cleanBytes.append(b)
        }
        return (String(bytes: cleanBytes, encoding: .ascii) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func describeIncomingPacket(_ data: Data) -> String {
        let fields = ProtobufReader.parseFields(from: data)
        let hexPreview = data.prefix(64).hexString + (data.count > 64 ? "…" : "")
        if fields.isEmpty {
            return "RAW(\(data.count)B): \(hexPreview)"
        }
        let summary = fields.prefix(8).map { f -> String in
            if let v = f.varintValue { return "f\(f.fieldNumber)=\(v)" }
            if let b = f.bytesValue { return "f\(f.fieldNumber)=[\(b.count)B]" }
            return "f\(f.fieldNumber)"
        }.joined(separator: ", ")
        return "PB(\(data.count)B): {\(summary)} | hex=\(hexPreview)"
    }
}
