import Foundation
import CoreBluetooth

final class WatchBLEManager: NSObject, ObservableObject {
    @Published var bluetoothState: CBManagerState = .unknown
    @Published var connectionPhase: WatchConnectionPhase = .demoPreview
    @Published var discoveredDevices: [DiscoveredWatch] = []
    @Published var connectedDeviceName: String = "Redmi Watch 2 · K65"
    @Published var discoveredServiceUUIDs: [String] = []
    @Published var discoveredGATTDetails: [String] = []
    @Published var hasWriteCharacteristic: Bool = false
    @Published var hardwareInfo: WatchHardwareInfo = WatchHardwareInfo()
    @Published var selectedWriteChannel: K65WriteChannel = .fdabData0003
    @Published var availableWriteChannels: [K65WriteChannel] = []

    var onLog: ((BLELogEntry.Direction, String) -> Void)?
    var onIncomingPayload: ((Data) -> Void)?
    var onUnexpectedDisconnect: ((String) -> Void)?

    private var centralManager: CBCentralManager!
    private var peripheralsByID: [UUID: CBPeripheral] = [:]
    private var activePeripheral: CBPeripheral?
    private var isUserInitiatedDisconnect: Bool = false
    private var channelCharacteristics: [K65WriteChannel: CBCharacteristic] = [:]
    private var safeReadCharacteristics: [CBCharacteristic] = []
    private var filterXiaomiOnly: Bool = false

    override init() {
        super.init()
        centralManager = CBCentralManager(delegate: self, queue: nil)
    }

    /// 零断连取回已在 iOS 系统蓝牙连接的 Redmi Watch 2（保护 2 张 NFC 交通卡，无需关蓝牙或解绑）
    @discardableResult
    func retrieveSystemConnectedWatches() -> Int {
        guard centralManager.state == .poweredOn else {
            onLog?(.warn, "系统蓝牙未开启或未授权 (state=\(centralManager.state.rawValue))")
            return 0
        }
        let services = [K65UUID.xiaomiWearService, K65UUID.xiaomiService, K65UUID.deviceInfoService]
        let connected = centralManager.retrieveConnectedPeripherals(withServices: services)
        var added = 0
        for p in connected {
            let name = p.name ?? "已连系统设备 (\(p.identifier.uuidString.prefix(6)))"
            peripheralsByID[p.identifier] = p
            let entry = DiscoveredWatch(
                id: p.identifier,
                name: name,
                rssi: 0,
                advertisesXiaomiService: true,
                advertisesFDAB: true,
                productID: name.localizedCaseInsensitiveContains("Redmi Watch 2") ? K65UUID.productID : nil,
                macAddress: nil,
                isSystemConnected: true
            )
            upsertDiscovered(entry)
            added += 1
        }
        if added > 0 {
            onLog?(.rx, "已从 iOS 共享 GATT 池零断连取回 \(added) 台系统已连设备（可直接点选连接）")
        } else {
            onLog?(.info, "系统 GATT 池暂未返回已连 FDAB/FE95/180A 设备，可点击扫描或确认手表处于蓝牙连接状态")
        }
        return added
    }

    func startScan(xiaomiServiceOnly: Bool = false) {
        guard centralManager.state == .poweredOn else {
            onLog?(.warn, "系统蓝牙未开启或未授权 (state=\(centralManager.state.rawValue))")
            return
        }
        filterXiaomiOnly = xiaomiServiceOnly
        discoveredDevices.removeAll()
        peripheralsByID.removeAll()
        connectionPhase = .scanning

        // 先取回系统已连手表（已连官方 App 时手表不发广播）
        _ = retrieveSystemConnectedWatches()

        // K65 实机实证：广播 ServiceUUIDs 为空 []，必须传 withServices: nil 并解析 ServiceData[FE95/FDAB]
        centralManager.scanForPeripherals(withServices: nil, options: [
            CBCentralManagerScanOptionAllowDuplicatesKey: false
        ])
        onLog?(.info, xiaomiServiceOnly
            ? "开始全量前台扫描并按 ServiceData[FE95/FDAB] 筛选小米/K65 设备…"
            : "开始扫描附近全部蓝牙手表设备（已兼容 K65 ServiceData 广播格式）…")
    }

    func stopScan() {
        centralManager.stopScan()
        if connectionPhase == .scanning {
            connectionPhase = activePeripheral == nil ? .demoPreview : .connected
        }
    }

    func connect(deviceID: UUID) {
        guard let peripheral = peripheralsByID[deviceID] else {
            onLog?(.warn, "未在扫描缓存中找到目标设备")
            return
        }
        centralManager.stopScan()
        activePeripheral = peripheral
        activePeripheral?.delegate = self
        connectedDeviceName = peripheral.name ?? "Redmi Watch 2"
        if let meta = discoveredDevices.first(where: { $0.id == deviceID }) {
            hardwareInfo.macAddress = meta.macAddress ?? hardwareInfo.macAddress
            hardwareInfo.productID = meta.productID ?? hardwareInfo.productID
        }
        connectionPhase = .connecting
        onLog?(.info, "正在连接 \(connectedDeviceName) (\(deviceID.uuidString.prefix(8))…) — 零解绑只读枚举 GATT 并订阅 FDAB/FE95")
        centralManager.connect(peripheral, options: nil)
    }

    func disconnect() {
        isUserInitiatedDisconnect = true
        if let peripheral = activePeripheral {
            centralManager.cancelPeripheralConnection(peripheral)
        }
        clearLiveChannels()
        activePeripheral = nil
        connectionPhase = .demoPreview
        onLog?(.info, "已断开蓝牙连接，切换回本地预览模式（手表绑定与交通卡不受影响）")
    }

    func readSafeDeviceInfo() {
        guard let peripheral = activePeripheral, peripheral.state == .connected else {
            onLog?(.warn, "当前未连接手表，无法执行只读特征查询")
            return
        }
        guard !safeReadCharacteristics.isEmpty else {
            onLog?(.info, "正在重新枚举服务以定位 180A / FDAB-0001 / FE95-0050…")
            peripheral.discoverServices(nil)
            return
        }
        for char in safeReadCharacteristics {
            peripheral.readValue(for: char)
        }
        onLog?(.info, "已发起 \(safeReadCharacteristics.count) 项安全只读查询（180A + FDAB/0001 + FE95/0050）")
    }

    func sendCommand(_ command: K65CommandFrame, channel: K65WriteChannel? = nil) {
        let targetChannel = channel ?? selectedWriteChannel
        let resolvedChar = channelCharacteristics[targetChannel]
            ?? availableWriteChannels.first.flatMap { channelCharacteristics[$0] }
        let actualChannel = channelCharacteristics[targetChannel] != nil
            ? targetChannel
            : (availableWriteChannels.first ?? targetChannel)

        if let peripheral = activePeripheral,
           peripheral.state == .connected,
           let char = resolvedChar {
            // K65 实机实证：FDAB (0002/0003) 与 FE95 (0051~0059) 仅支持 write-without-response
            guard char.properties.contains(.writeWithoutResponse) || char.properties.contains(.write) else {
                onLog?(.warn, "通道 \(actualChannel.shortLabel) 不具备写入属性，已中止下发")
                return
            }
            let writeType: CBCharacteristicWriteType = char.properties.contains(.writeWithoutResponse)
                ? .withoutResponse
                : .withResponse
            peripheral.writeValue(command.payload, for: char, type: writeType)
            onLog?(.tx, "[LIVE \(actualChannel.shortLabel)] \(command.firmwareSymbol) | \(command.summary) | hex=\(command.payload.hexString)")
        } else {
            onLog?(.tx, "[预览模拟 \(actualChannel.shortLabel)] \(command.firmwareSymbol) | \(command.summary)")
        }
    }

    func sendRawHex(_ hex: String, channel: K65WriteChannel? = nil) -> Bool {
        guard let data = KeychainStore.hexToData(hex) else {
            onLog?(.warn, "无效十六进制载荷：\(hex)")
            return false
        }
        let target = channel ?? selectedWriteChannel
        let frame = K65CommandFrame(
            summary: "实验室自定义载荷 (\(data.count)B -> \(target.shortLabel))",
            firmwareSymbol: "LAB_RAW_WRITE",
            payload: data
        )
        sendCommand(frame, channel: target)
        return true
    }

    func initiateAuthHandshakeIfAvailable(channel: K65WriteChannel? = nil) {
        guard let hexKey = KeychainStore.loadAuthKey(),
              let keyData = KeychainStore.hexToData(hexKey) else {
            onLog?(.info, "未配置 32 位 Auth Key；当前保留系统蓝牙绑定（ANCS 通知 / AMS 音乐可用），如需验证私有健康通道请先填入 32 位 token")
            return
        }
        let nonce = XiaomiCrypto.randomNonce(length: 16)
        let cmd = XiaomiWearProtocol.buildAuthVerify(authKey: keyData, phoneNonce: nonce)
        if activePeripheral?.state == .connected {
            connectionPhase = .authenticating
        }
        sendCommand(cmd, channel: channel)
        if activePeripheral?.state == .connected {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                guard let self, self.connectionPhase == .authenticating else { return }
                self.connectionPhase = .connected
            }
        }
    }

    private func clearLiveChannels() {
        channelCharacteristics.removeAll()
        safeReadCharacteristics.removeAll()
        availableWriteChannels.removeAll()
        hasWriteCharacteristic = false
    }

    private func upsertDiscovered(_ entry: DiscoveredWatch) {
        DispatchQueue.main.async {
            if let idx = self.discoveredDevices.firstIndex(where: { $0.id == entry.id }) {
                let prev = self.discoveredDevices[idx]
                var merged = entry
                if prev.isSystemConnected { merged.isSystemConnected = true }
                if merged.macAddress == nil { merged.macAddress = prev.macAddress }
                if merged.productID == nil { merged.productID = prev.productID }
                self.discoveredDevices[idx] = merged
            } else {
                self.discoveredDevices.append(entry)
            }
            self.discoveredDevices.sort { lhs, rhs in
                if lhs.isSystemConnected != rhs.isSystemConnected { return lhs.isSystemConnected }
                if lhs.isK65Matched != rhs.isK65Matched { return lhs.isK65Matched }
                if lhs.advertisesFDAB != rhs.advertisesFDAB { return lhs.advertisesFDAB }
                if lhs.advertisesXiaomiService != rhs.advertisesXiaomiService { return lhs.advertisesXiaomiService }
                return lhs.rssi > rhs.rssi
            }
        }
    }

    private func shortUUID(_ uuid: CBUUID) -> String {
        let s = uuid.uuidString.uppercased()
        if s.hasPrefix("0000") && s.hasSuffix("-0000-1000-8000-00805F9B34FB") {
            let start = s.index(s.startIndex, offsetBy: 4)
            let end = s.index(s.startIndex, offsetBy: 8)
            return String(s[start..<end])
        }
        return s
    }

    private func propertiesDescription(_ props: CBCharacteristicProperties) -> String {
        var list: [String] = []
        if props.contains(.read) { list.append("R") }
        if props.contains(.writeWithoutResponse) { list.append("WNR") }
        if props.contains(.write) { list.append("W") }
        if props.contains(.notify) { list.append("N") }
        if props.contains(.indicate) { list.append("I") }
        return list.joined(separator: ",")
    }
}

extension WatchBLEManager: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        DispatchQueue.main.async {
            self.bluetoothState = central.state
            self.onLog?(.info, "CoreBluetooth 状态变更: \(self.stateDescription(central.state))")
            if central.state == .poweredOn {
                _ = self.retrieveSystemConnectedWatches()
            }
        }
    }

    func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let localName = (advertisementData[CBAdvertisementDataLocalNameKey] as? String)
            ?? peripheral.name
            ?? ""
        let advServices = (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID]) ?? []
        let serviceData = (advertisementData[CBAdvertisementDataServiceDataKey] as? [CBUUID: Data]) ?? [:]

        let fe95Data = serviceData[K65UUID.xiaomiService]
        let fdabData = serviceData[K65UUID.xiaomiWearService]
        let hasFE95 = fe95Data != nil || advServices.contains(K65UUID.xiaomiService)
        let hasFDAB = fdabData != nil || advServices.contains(K65UUID.xiaomiWearService)

        var parsedPID: UInt16? = nil
        var parsedMAC: String? = nil
        if let fe95Data {
            let parsed = XiaomiWearProtocol.parseMiBeaconFE95(fe95Data)
            parsedPID = parsed.productID
            parsedMAC = parsed.macAddress
        }

        let nameLooksXiaomi = localName.localizedCaseInsensitiveContains("redmi")
            || localName.localizedCaseInsensitiveContains("watch")
            || localName.localizedCaseInsensitiveContains("xiaomi")
            || localName.localizedCaseInsensitiveContains("m2102w1")

        let isXiaomiLike = hasFE95 || hasFDAB || parsedPID == K65UUID.productID || nameLooksXiaomi
        if filterXiaomiOnly && !isXiaomiLike {
            return
        }
        if localName.isEmpty && !hasFE95 && !hasFDAB {
            return
        }

        let displayName = localName.isEmpty
            ? (parsedPID == K65UUID.productID ? "Redmi Watch 2 (0x1467)" : "Xiaomi BLE (\(peripheral.identifier.uuidString.prefix(6)))")
            : localName
        peripheralsByID[peripheral.identifier] = peripheral

        let entry = DiscoveredWatch(
            id: peripheral.identifier,
            name: displayName,
            rssi: RSSI.intValue,
            advertisesXiaomiService: hasFE95 || hasFDAB,
            advertisesFDAB: hasFDAB,
            productID: parsedPID,
            macAddress: parsedMAC,
            isSystemConnected: false
        )
        upsertDiscovered(entry)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        DispatchQueue.main.async {
            self.isUserInitiatedDisconnect = false
            self.clearLiveChannels()
            self.connectionPhase = .connected
            self.discoveredServiceUUIDs.removeAll()
            self.discoveredGATTDetails.removeAll()
            self.onLog?(.rx, "蓝牙连接建立: \(peripheral.name ?? "Unknown")，开始只读枚举全部 GATT 服务…")
            peripheral.discoverServices(nil)
        }
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        DispatchQueue.main.async {
            self.clearLiveChannels()
            self.connectionPhase = .disconnected
            self.onLog?(.warn, "连接失败: \(error?.localizedDescription ?? "未知错误")")
        }
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        DispatchQueue.main.async {
            let unexpected = !self.isUserInitiatedDisconnect
            self.isUserInitiatedDisconnect = false
            self.clearLiveChannels()
            self.connectionPhase = .disconnected
            self.onLog?(.warn, "蓝牙已断开: \(error?.localizedDescription ?? "主动断开")")
            if unexpected {
                self.onUnexpectedDisconnect?(self.connectedDeviceName)
            }
        }
    }

    private func stateDescription(_ state: CBManagerState) -> String {
        switch state {
        case .poweredOn: return "已开启"
        case .poweredOff: return "已关闭"
        case .unauthorized: return "未授权"
        case .unsupported: return "设备不支持 BLE"
        case .resetting: return "重置中"
        default: return "未知"
        }
    }
}

extension WatchBLEManager: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        if let error {
            onLog?(.warn, "发现服务出错: \(error.localizedDescription)")
            return
        }
        guard let services = peripheral.services else { return }
        for svc in services {
            let short = shortUUID(svc.uuid)
            DispatchQueue.main.async {
                if !self.discoveredServiceUUIDs.contains(short) {
                    self.discoveredServiceUUIDs.append(short)
                }
            }
            onLog?(.rx, "GATT Service: 0x\(short)")
            peripheral.discoverCharacteristics(nil, for: svc)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        if let error {
            onLog?(.warn, "发现特征出错 (\(shortUUID(service.uuid))): \(error.localizedDescription)")
            return
        }
        guard let chars = service.characteristics else { return }
        let svcShort = shortUUID(service.uuid)

        for char in chars {
            let charShort = shortUUID(char.uuid)
            let propsText = propertiesDescription(char.properties)
            let detail = "0x\(svcShort) / 0x\(charShort) [\(propsText)]"
            DispatchQueue.main.async {
                if !self.discoveredGATTDetails.contains(detail) {
                    self.discoveredGATTDetails.append(detail)
                }
            }
            onLog?(.rx, "  \(detail)")

            // 1. 0x180A Device Information：安全读取公开字段（明确跳过 2A28 栈泄漏残留）
            if service.uuid == K65UUID.deviceInfoService {
                let safe180A: Set<CBUUID> = [
                    K65UUID.devInfoManufacturer,
                    K65UUID.devInfoSerialNumber,
                    K65UUID.devInfoFirmwareRev,
                    K65UUID.devInfoHardwareRev
                ]
                if safe180A.contains(char.uuid) && char.properties.contains(.read) {
                    safeReadCharacteristics.append(char)
                    peripheral.readValue(for: char)
                }
                continue
            }

            // 2. 0xFDAB Xiaomi Wear 主服务（实机核心发现）
            if service.uuid == K65UUID.xiaomiWearService {
                if char.uuid == K65UUID.wearSDP && char.properties.contains(.read) {
                    safeReadCharacteristics.append(char)
                    peripheral.readValue(for: char)
                } else if char.uuid == K65UUID.wearControl {
                    registerChannel(.fdabControl0002, char: char, on: peripheral)
                } else if char.uuid == K65UUID.wearData {
                    registerChannel(.fdabData0003, char: char, on: peripheral)
                }
                continue
            }

            // 3. 0xFE95 Xiaomi MiBeacon / Auth 服务
            if service.uuid == K65UUID.xiaomiService {
                if char.uuid == K65UUID.miVersion && char.properties.contains(.read) {
                    safeReadCharacteristics.append(char)
                    peripheral.readValue(for: char)
                } else if char.uuid == K65UUID.miWearAuthSIG {
                    registerChannel(.fe95Auth0051, char: char, on: peripheral)
                } else if char.uuid == K65UUID.miWearDataSIG {
                    registerChannel(.fe95Data0052, char: char, on: peripheral)
                }
            }
        }
    }

    private func registerChannel(_ channel: K65WriteChannel, char: CBCharacteristic, on peripheral: CBPeripheral) {
        if char.properties.contains(.notify) {
            peripheral.setNotifyValue(true, for: char)
            onLog?(.info, "已订阅通知通道: \(channel.shortLabel)")
        }
        if char.properties.contains(.writeWithoutResponse) || char.properties.contains(.write) {
            channelCharacteristics[channel] = char
            DispatchQueue.main.async {
                let ordered = K65WriteChannel.allCases.filter { self.channelCharacteristics[$0] != nil }
                self.availableWriteChannels = ordered
                self.hasWriteCharacteristic = !ordered.isEmpty
                if !ordered.contains(self.selectedWriteChannel), let preferred = ordered.first {
                    self.selectedWriteChannel = preferred
                }
            }
            onLog?(.info, "已就绪写入通道: \(channel.shortLabel) (仅 WNR)")
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        if let error {
            onLog?(.warn, "读取/通知出错 (\(shortUUID(characteristic.uuid))): \(error.localizedDescription)")
            return
        }
        guard let value = characteristic.value, !value.isEmpty else { return }
        let svcShort = characteristic.service.map { shortUUID($0.uuid) } ?? "----"
        let charShort = shortUUID(characteristic.uuid)

        // 处理标准只读设备信息与 SDP/版本特征
        if characteristic.service?.uuid == K65UUID.deviceInfoService {
            DispatchQueue.main.async {
                switch characteristic.uuid {
                case K65UUID.devInfoManufacturer:
                    let text = XiaomiWearProtocol.sanitizeDeviceInfoString(value, maxLength: 32)
                    self.hardwareInfo.manufacturer = text
                    self.onLog?(.rx, "[180A/2A29] 厂商: \(text)")
                case K65UUID.devInfoSerialNumber:
                    // 实机实证：仅前 20 字节为真实 ASCII SN，尾部为 Apollo3 SRAM 栈残留
                    let sn = XiaomiWearProtocol.sanitizeDeviceInfoString(value, maxLength: 20)
                    let masked = sn.count >= 8 ? "\(sn.prefix(4))…\(sn.suffix(4))" : sn
                    self.hardwareInfo.serialNumber = sn
                    self.onLog?(.rx, "[180A/2A25] SN(已截断防栈残留): \(masked) (raw=\(value.count)B)")
                case K65UUID.devInfoFirmwareRev:
                    let ver = XiaomiWearProtocol.sanitizeDeviceInfoString(value, maxLength: 20)
                    self.hardwareInfo.bleStackRevision = ver
                    self.onLog?(.rx, "[180A/2A26] BLE 协议栈版本: \(ver)")
                case K65UUID.devInfoHardwareRev:
                    let hw = XiaomiWearProtocol.sanitizeDeviceInfoString(value, maxLength: 20)
                    self.hardwareInfo.hardwareRevision = hw
                    self.onLog?(.rx, "[180A/2A27] 硬件版本: \(hw)")
                default:
                    break
                }
            }
            return
        }

        if characteristic.uuid == K65UUID.wearSDP {
            DispatchQueue.main.async {
                self.hardwareInfo.wearSDPHex = value.hexString
                self.onLog?(.rx, "[FDAB/0001] Wear SDP (\(value.count)B): \(value.hexString)")
            }
            return
        }

        if characteristic.uuid == K65UUID.miVersion {
            DispatchQueue.main.async {
                self.hardwareInfo.miServiceVersionHex = value.hexString
                let ascii = XiaomiWearProtocol.sanitizeDeviceInfoString(value, maxLength: 24)
                let suffix = ascii.isEmpty ? "" : " (\"\(ascii)\")"
                self.onLog?(.rx, "[FE95/0050] Mi Service 版本 (\(value.count)B): \(value.hexString)\(suffix)")
            }
            return
        }

        let desc = XiaomiWearProtocol.describeIncomingPacket(value)
        DispatchQueue.main.async {
            self.onLog?(.rx, "[\(svcShort)/\(charShort)] \(desc)")
            self.onIncomingPayload?(value)
        }
    }
}
