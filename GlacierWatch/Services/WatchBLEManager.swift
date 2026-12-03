import Foundation
import CoreBluetooth

final class WatchBLEManager: NSObject, ObservableObject {
    @Published var bluetoothState: CBManagerState = .unknown
    @Published var connectionPhase: WatchConnectionPhase = .demoPreview
    @Published var discoveredDevices: [DiscoveredWatch] = []
    @Published var connectedDeviceName: String = "Redmi Watch 2 · K65"
    @Published var discoveredServiceUUIDs: [String] = []
    @Published var hasWriteCharacteristic: Bool = false

    var onLog: ((BLELogEntry.Direction, String) -> Void)?
    var onIncomingPayload: ((Data) -> Void)?

    private var centralManager: CBCentralManager!
    private var peripheralsByID: [UUID: CBPeripheral] = [:]
    private var activePeripheral: CBPeripheral?
    private var writeCharacteristic: CBCharacteristic?
    private var notifyCharacteristic: CBCharacteristic?

    override init() {
        super.init()
        centralManager = CBCentralManager(delegate: self, queue: nil)
    }

    func startScan(xiaomiServiceOnly: Bool = false) {
        guard centralManager.state == .poweredOn else {
            onLog?(.warn, "系统蓝牙未开启或未授权 (state=\(centralManager.state.rawValue))")
            return
        }
        discoveredDevices.removeAll()
        peripheralsByID.removeAll()
        connectionPhase = .scanning

        let services: [CBUUID]? = xiaomiServiceOnly ? [K65UUID.xiaomiService] : nil
        centralManager.scanForPeripherals(withServices: services, options: [
            CBCentralManagerScanOptionAllowDuplicatesKey: false
        ])
        onLog?(.info, xiaomiServiceOnly ? "开始扫描 0xFE95 蓝牙设备…" : "开始扫描附近全部蓝牙手表设备…")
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
        connectionPhase = .connecting
        onLog?(.info, "正在连接 \(connectedDeviceName) (\(deviceID.uuidString.prefix(8))…) — 将触发 iOS 系统配对以激活 ANCS/AMS")
        centralManager.connect(peripheral, options: nil)
    }

    func disconnect() {
        if let peripheral = activePeripheral {
            centralManager.cancelPeripheralConnection(peripheral)
        }
        activePeripheral = nil
        writeCharacteristic = nil
        notifyCharacteristic = nil
        hasWriteCharacteristic = false
        connectionPhase = .demoPreview
        onLog?(.info, "已断开蓝牙连接，切换回本地预览模式")
    }

    func sendCommand(_ command: K65CommandFrame) {
        if let peripheral = activePeripheral,
           peripheral.state == .connected,
           let char = writeCharacteristic {
            let writeType: CBCharacteristicWriteType = char.properties.contains(.writeWithoutResponse)
                ? .withoutResponse
                : .withResponse
            peripheral.writeValue(command.payload, for: char, type: writeType)
            onLog?(.tx, "[LIVE] \(command.firmwareSymbol) | \(command.summary) | hex=\(command.payload.hexString)")
        } else {
            onLog?(.tx, "[预览模拟] \(command.firmwareSymbol) | \(command.summary)")
        }
    }

    func sendRawHex(_ hex: String) -> Bool {
        guard let data = KeychainStore.hexToData(hex) else {
            onLog?(.warn, "无效十六进制载荷：\(hex)")
            return false
        }
        let frame = K65CommandFrame(
            summary: "实验室自定义载荷 (\(data.count)B)",
            firmwareSymbol: "LAB_RAW_WRITE",
            payload: data
        )
        sendCommand(frame)
        return true
    }

    func initiateAuthHandshakeIfAvailable() {
        guard let hexKey = KeychainStore.loadAuthKey(),
              let keyData = KeychainStore.hexToData(hexKey) else {
            onLog?(.info, "未配置 32 位 Auth Key；当前保留系统蓝牙绑定（ANCS 通知 / AMS 音乐可用），如需解密私有健康通道请填入 Auth Key")
            return
        }
        let nonce = XiaomiCrypto.randomNonce(length: 16)
        let cmd = XiaomiWearProtocol.buildAuthVerify(authKey: keyData, phoneNonce: nonce)
        if activePeripheral?.state == .connected {
            connectionPhase = .authenticating
        }
        sendCommand(cmd)
        if activePeripheral?.state == .connected {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                guard let self, self.connectionPhase == .authenticating else { return }
                self.connectionPhase = .connected
            }
        }
    }
}

extension WatchBLEManager: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        DispatchQueue.main.async {
            self.bluetoothState = central.state
            self.onLog?(.info, "CoreBluetooth 状态变更: \(self.stateDescription(central.state))")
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
        let hasXiaomiSvc = advServices.contains(K65UUID.xiaomiService)

        // 过滤无名杂讯设备，但始终保留任何广播 FE95 或含 Redmi/Xiaomi/Watch 字样的设备
        if localName.isEmpty && !hasXiaomiSvc {
            return
        }

        let displayName = localName.isEmpty ? "Xiaomi BLE (\(peripheral.identifier.uuidString.prefix(6)))" : localName
        peripheralsByID[peripheral.identifier] = peripheral

        let entry = DiscoveredWatch(
            id: peripheral.identifier,
            name: displayName,
            rssi: RSSI.intValue,
            advertisesXiaomiService: hasXiaomiSvc
        )

        DispatchQueue.main.async {
            if let idx = self.discoveredDevices.firstIndex(where: { $0.id == entry.id }) {
                self.discoveredDevices[idx] = entry
            } else {
                self.discoveredDevices.append(entry)
                self.discoveredDevices.sort { lhs, rhs in
                    if lhs.advertisesXiaomiService != rhs.advertisesXiaomiService {
                        return lhs.advertisesXiaomiService
                    }
                    return lhs.rssi > rhs.rssi
                }
            }
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        DispatchQueue.main.async {
            self.connectionPhase = .connected
            self.discoveredServiceUUIDs.removeAll()
            self.onLog?(.rx, "蓝牙物理连接成功: \(peripheral.name ?? "Unknown")，开始枚举全部 GATT 服务…")
            peripheral.discoverServices(nil)
        }
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        DispatchQueue.main.async {
            self.connectionPhase = .disconnected
            self.onLog?(.warn, "连接失败: \(error?.localizedDescription ?? "未知错误")")
        }
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        DispatchQueue.main.async {
            self.writeCharacteristic = nil
            self.notifyCharacteristic = nil
            self.hasWriteCharacteristic = false
            self.connectionPhase = .disconnected
            self.onLog?(.warn, "蓝牙已断开: \(error?.localizedDescription ?? "主动断开")")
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
            DispatchQueue.main.async {
                self.discoveredServiceUUIDs.append(svc.uuid.uuidString)
            }
            onLog?(.rx, "GATT Service: \(svc.uuid.uuidString)")
            peripheral.discoverCharacteristics(nil, for: svc)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        if let error {
            onLog?(.warn, "发现特征出错 (\(service.uuid.uuidString)): \(error.localizedDescription)")
            return
        }
        guard let chars = service.characteristics else { return }
        for char in chars {
            onLog?(.rx, "  Char \(char.uuid.uuidString) props=0x\(String(char.properties.rawValue, radix: 16))")
            let isKnownNotify = (char.uuid == K65UUID.miWearNotifySIG || char.uuid == K65UUID.miWearNotifyCustom)
            let isKnownWrite = (char.uuid == K65UUID.miWearWriteSIG || char.uuid == K65UUID.miWearWriteCustom)

            if isKnownNotify || (notifyCharacteristic == nil && service.uuid == K65UUID.xiaomiService && char.properties.contains(.notify)) {
                notifyCharacteristic = char
                peripheral.setNotifyValue(true, for: char)
                onLog?(.info, "已订阅通知通道: \(char.uuid.uuidString)")
            }
            if isKnownWrite || (writeCharacteristic == nil && service.uuid == K65UUID.xiaomiService && (char.properties.contains(.write) || char.properties.contains(.writeWithoutResponse))) {
                writeCharacteristic = char
                DispatchQueue.main.async {
                    self.hasWriteCharacteristic = true
                }
                onLog?(.info, "已绑定写入通道: \(char.uuid.uuidString)")
            }
        }
        if writeCharacteristic != nil {
            initiateAuthHandshakeIfAvailable()
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        if let error {
            onLog?(.warn, "读取通知出错: \(error.localizedDescription)")
            return
        }
        guard let value = characteristic.value, !value.isEmpty else { return }
        let desc = XiaomiWearProtocol.describeIncomingPacket(value)
        DispatchQueue.main.async {
            self.onLog?(.rx, "[\(characteristic.uuid.uuidString.prefix(8))] \(desc)")
            self.onIncomingPayload?(value)
        }
    }
}
