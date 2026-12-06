import Foundation
import CoreBluetooth

/// Redmi Watch 2 (`midr.watch.k65`) 完整 `XiaomiBleProtocolV1` L1 加密传输与自动握手管理器
/// 对齐 `XiaomiCharacteristicV1.java` 与 `MiProtocolV1.swift`：
/// - `0xFE95 / 0x0052` (`txCharacteristic`)：Phone -> Watch 写入主通道 + Notify 接收手表 `00 00 03 00` / `00 00 01 xx` ACK
/// - `0xFE95 / 0x0051` (`rxCharacteristic`)：Watch -> Phone 通知主通道 + Phone 向 `0051` 回写 `00 00 03 00` / `00 00 01 xx` ACK（含 `00 00 01 05` 缺失分片重传请求）
/// - `0xFE95 / 0x0053` (`activityCharacteristic`)：Activity 分片数据 Notify 通道 + L1 ACK 回写
final class WatchBLEManager: NSObject, ObservableObject {
    @Published var bluetoothState: CBManagerState = .unknown
    @Published var connectionPhase: WatchConnectionPhase = .demoPreview
    @Published var discoveredDevices: [DiscoveredWatch] = []
    @Published var connectedDeviceName: String = "Redmi Watch 2 · K65"
    @Published var discoveredServiceUUIDs: [String] = []
    @Published var discoveredGATTDetails: [String] = []
    @Published var hasWriteCharacteristic: Bool = false
    @Published var hardwareInfo: WatchHardwareInfo = WatchHardwareInfo()
    @Published var selectedWriteChannel: K65WriteChannel = .fe95Data0052
    @Published var availableWriteChannels: [K65WriteChannel] = []
    @Published var installedWatchfaces: [InstalledWatchfaceItem] = []
    @Published var isAuthenticated: Bool = false

    var onLog: ((BLELogEntry.Direction, String) -> Void)?
    var onIncomingPayload: ((Data) -> Void)?
    var onParsedEvent: ((XiaomiParsedEvent) -> Void)?
    var onAuthenticated: (() -> Void)?
    var onUnexpectedDisconnect: ((String) -> Void)?

    private var centralManager: CBCentralManager!
    private var peripheralsByID: [UUID: CBPeripheral] = [:]
    private var activePeripheral: CBPeripheral?
    private var isUserInitiatedDisconnect: Bool = false
    private var channelCharacteristics: [K65WriteChannel: CBCharacteristic] = [:]
    private var safeReadCharacteristics: [CBCharacteristic] = []
    private var filterXiaomiOnly: Bool = false

    // XiaomiBleProtocolV1 Dedicated Characteristics on 0xFE95
    private var txCharacteristic: CBCharacteristic?       // 0x0052
    private var rxCharacteristic: CBCharacteristic?       // 0x0051
    private var activityCharacteristic: CBCharacteristic? // 0x0053
    private var uploadCharacteristic: CBCharacteristic?   // 0x0055
    private var rxNotifyEnabled: Bool = false
    private var txNotifyEnabled: Bool = false
    private var autoHandshakeScheduled: Bool = false

    // miwear-auth + AES-128-CCM Session State
    private var sessionKeys: XiaomiCrypto.SessionKeys?
    private var pendingPhoneNonce: Data?
    private var encryptedIndex: UInt16 = 1 // index = 0 专用于 Auth Step 2 CompanionDevice
    private var lastAutoRehandshakeAt: Date = .distantPast

    // L1 TX FIFO Flow-Control Queue & Chunking State
    private var pendingFrames: [K65CommandFrame] = []
    private var deferredEncryptedFrames: [K65CommandFrame] = []
    private var waitingAck: Bool = false
    private var sendingChunked: Bool = false
    private var currentTxChunkStream: Data?
    private var currentTxChunkPayloadSize: Int = 242
    private var ackTimeoutWorkItem: DispatchWorkItem?

    // L1 RX Multi-Packet Reassembly State (0x0051) + Missing Chunk NACK Retry
    private var rxExpectedEncrypted: Bool = true
    private var rxExpectedChunks: Int = 0
    private var rxChunks: [Int: Data] = [:]
    private var rxChunkTimeoutWorkItem: DispatchWorkItem?
    private var rxMissingRetryCount: Int = 0

    // L1 Activity Multi-Packet ACK State (0x0053)
    private var actExpectedChunks: Int = 0
    private var actReceivedCount: Int = 0

    private static let singlePacketAck = Data([0x00, 0x00, 0x03, 0x00])
    private static let chunkStartAck   = Data([0x00, 0x00, 0x01, 0x01])
    private static let chunkEndAck     = Data([0x00, 0x00, 0x01, 0x00])

    override init() {
        super.init()
        centralManager = CBCentralManager(delegate: self, queue: nil)
    }

    // MARK: - Discovery & Auto-Connect (Zero Unbind / Safe for NFC Transit Cards)

    @discardableResult
    func retrieveSystemConnectedWatches(autoConnectIfKeyPresent: Bool = false) -> Int {
        guard centralManager.state == .poweredOn else {
            onLog?(.warn, "系统蓝牙未开启或未授权 (state=\(centralManager.state.rawValue))")
            return 0
        }
        let services = [K65UUID.xiaomiService, K65UUID.xiaomiWearService, K65UUID.deviceInfoService]
        let connected = centralManager.retrieveConnectedPeripherals(withServices: services)
        var added = 0
        var preferredID: UUID? = nil

        for p in connected {
            let name = p.name ?? "已连系统设备 (\(p.identifier.uuidString.prefix(6)))"
            peripheralsByID[p.identifier] = p
            let isWatch = name.localizedCaseInsensitiveContains("Redmi Watch")
                || name.localizedCaseInsensitiveContains("Watch")
                || name.localizedCaseInsensitiveContains("Xiaomi")
            if isWatch && preferredID == nil {
                preferredID = p.identifier
            }
            let entry = DiscoveredWatch(
                id: p.identifier,
                name: name,
                rssi: 0,
                advertisesXiaomiService: true,
                advertisesFDAB: true,
                productID: isWatch ? K65UUID.productID : nil,
                macAddress: nil,
                isSystemConnected: true
            )
            upsertDiscovered(entry)
            added += 1
        }

        if added > 0 {
            onLog?(.rx, "已从 iOS 共享 GATT 池零断连取回 \(added) 台系统已连手表")
            if autoConnectIfKeyPresent,
               !isUserInitiatedDisconnect,
               activePeripheral == nil,
               KeychainStore.loadAuthKey() != nil,
               let targetID = preferredID ?? connected.first?.identifier {
                connect(deviceID: targetID)
            }
        } else {
            onLog?(.info, "系统 GATT 池暂未返回已连手表，可点击扫描或确认手表处于蓝牙连接状态")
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

        _ = retrieveSystemConnectedWatches(autoConnectIfKeyPresent: false)

        centralManager.scanForPeripherals(withServices: nil, options: [
            CBCentralManagerScanOptionAllowDuplicatesKey: false
        ])
        onLog?(.info, xiaomiServiceOnly
            ? "开始全量扫描并按 ServiceData[FE95/FDAB] 筛选 Redmi Watch 2…"
            : "开始扫描附近全部蓝牙手表设备…")
    }

    func stopScan() {
        centralManager.stopScan()
        if connectionPhase == .scanning {
            if activePeripheral?.state == .connected {
                connectionPhase = isAuthenticated ? .authenticated : .connected
            } else {
                connectionPhase = .demoPreview
            }
        }
    }

    func connect(deviceID: UUID) {
        guard let peripheral = peripheralsByID[deviceID] else {
            onLog?(.warn, "未在扫描列表中找到目标设备")
            return
        }
        isUserInitiatedDisconnect = false
        centralManager.stopScan()
        activePeripheral = peripheral
        activePeripheral?.delegate = self
        connectedDeviceName = peripheral.name ?? "Redmi Watch 2"
        if let meta = discoveredDevices.first(where: { $0.id == deviceID }) {
            hardwareInfo.macAddress = meta.macAddress ?? hardwareInfo.macAddress
            hardwareInfo.productID = meta.productID ?? hardwareInfo.productID
        }
        connectionPhase = .connecting
        onLog?(.info, "正在连接 \(connectedDeviceName) (\(deviceID.uuidString.prefix(8))…) — 准备订阅 FE95/0051+0052 并自动握手")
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
        onLog?(.info, "已断开蓝牙连接，切换回本地预览模式（手表绑定与 2 张 NFC 交通卡不受影响）")
    }

    func readSafeDeviceInfo() {
        guard let peripheral = activePeripheral, peripheral.state == .connected else {
            onLog?(.warn, "当前未连接手表，无法执行只读特征查询")
            return
        }
        guard !safeReadCharacteristics.isEmpty else {
            peripheral.discoverServices(nil)
            return
        }
        for char in safeReadCharacteristics {
            peripheral.readValue(for: char)
        }
        onLog?(.info, "已发起 \(safeReadCharacteristics.count) 项公开只读查询（180A + FDAB/0001 + FE95/0050）")
    }

    // MARK: - 2-Step miwear-auth Handshake (`1,26` -> `1,27` -> AES-128-CCM)

    func initiateAuthHandshakeIfAvailable(channel: K65WriteChannel? = nil) {
        startEncryptedHandshake(isAutoRecovery: false)
    }

    func startEncryptedHandshake(isAutoRecovery: Bool = false) {
        guard let hexKey = KeychainStore.loadAuthKey(),
              let keyData = KeychainStore.hexToData(hexKey),
              keyData.count >= 16 else {
            onLog?(.info, "尚未配置 32 位 Auth Key；请先在「蓝牙配对」页粘贴密钥以启用 AES-128-CCM 加密通道")
            return
        }

        guard let peripheral = activePeripheral,
              peripheral.state == .connected,
              txCharacteristic != nil || channelCharacteristics[.fe95Data0052] != nil else {
            onLog?(.warn, "蓝牙尚未就绪 FE95/0052 通道，待连接完成后将自动发起加密握手")
            return
        }

        cancelAckTimeout()
        cancelRxChunkTimeout()
        waitingAck = false
        sendingChunked = false
        currentTxChunkStream = nil
        rxExpectedChunks = 0
        rxChunks.removeAll()

        pendingFrames.removeAll { !$0.requiresEncryption }
        if !pendingFrames.isEmpty {
            let carry = pendingFrames.filter(\.requiresEncryption)
            deferredEncryptedFrames.append(contentsOf: carry)
            pendingFrames.removeAll()
        }

        isAuthenticated = false
        sessionKeys = nil
        encryptedIndex = 1
        connectionPhase = .authenticating

        let nonce = XiaomiCrypto.randomNonce(length: 16)
        pendingPhoneNonce = nonce
        let step1 = XiaomiWearProtocol.buildAuthAppVerify(phoneNonce: nonce)
        onLog?(.info, isAutoRecovery
            ? "检测到会话密钥变更，正在自动重新执行 miwear-auth 双向握手…"
            : "开始执行 miwear-auth Step 1 挑战握手 (FE95/0052 -> 1,26)…")

        pendingFrames.insert(step1, at: 0)
        drainTxQueue()
    }

    private func triggerAutoRehandshakeIfNeeded(reason: String) {
        let now = Date()
        guard now.timeIntervalSince(lastAutoRehandshakeAt) >= 3.0 else { return }
        guard KeychainStore.loadAuthKey() != nil else { return }
        lastAutoRehandshakeAt = now
        onLog?(.warn, "[\(reason)] 自动重跑一次 miwear-auth 握手以恢复加密计数器…")
        startEncryptedHandshake(isAutoRecovery: true)
    }

    // MARK: - Command Dispatch & L1 Framing (`XiaomiCharacteristicV1`)

    func sendCommand(_ command: K65CommandFrame, channel: K65WriteChannel? = nil) {
        if let explicit = channel, (explicit == .fdabData0003 || explicit == .fdabControl0002) {
            sendRawFrameOnChannel(command, channel: explicit)
            return
        }

        // 若尚未连接，尝试自动零断连取回系统已连手表并将指令放入握手后待发队列
        if activePeripheral == nil || activePeripheral?.state != .connected {
            if command.requiresEncryption && KeychainStore.loadAuthKey() != nil {
                deferredEncryptedFrames.append(command)
                if activePeripheral == nil {
                    _ = retrieveSystemConnectedWatches(autoConnectIfKeyPresent: true)
                }
            }
            onLog?(.tx, "[待连缓存/预览 FE95/0052] \(command.firmwareSymbol) | \(command.summary)")
            return
        }

        guard txCharacteristic != nil || channelCharacteristics[.fe95Data0052] != nil else {
            if command.requiresEncryption {
                deferredEncryptedFrames.append(command)
            }
            return
        }

        if command.requiresEncryption && (!isAuthenticated || sessionKeys == nil) {
            if KeychainStore.loadAuthKey() != nil {
                deferredEncryptedFrames.append(command)
                if connectionPhase != .authenticating {
                    startEncryptedHandshake(isAutoRecovery: false)
                }
                return
            } else {
                onLog?(.warn, "未配置 32 位 Auth Key，无法加密发送：\(command.summary)")
                return
            }
        }

        pendingFrames.append(command)
        drainTxQueue()
    }

    func enqueueCommands(_ commands: [K65CommandFrame]) {
        for cmd in commands {
            sendCommand(cmd)
        }
    }

    func sendRawHex(_ hex: String, channel: K65WriteChannel? = nil) -> Bool {
        guard let data = KeychainStore.hexToData(hex) else {
            onLog?(.warn, "无效十六进制载荷：\(hex)")
            return false
        }
        let target = channel ?? selectedWriteChannel
        let rawFrame = K65CommandFrame(
            summary: "实验室原始载荷 (\(data.count)B -> \(target.shortLabel))",
            firmwareSymbol: "LAB_RAW_WRITE",
            payload: data,
            requiresEncryption: false
        )
        sendRawFrameOnChannel(rawFrame, channel: target)
        return true
    }

    private func sendRawFrameOnChannel(_ command: K65CommandFrame, channel: K65WriteChannel) {
        guard let peripheral = activePeripheral,
              peripheral.state == .connected,
              let char = channelCharacteristics[channel] else {
            onLog?(.tx, "[预览模拟 \(channel.shortLabel)] \(command.summary)")
            return
        }
        let writeType: CBCharacteristicWriteType = char.properties.contains(.writeWithoutResponse) ? .withoutResponse : .withResponse
        peripheral.writeValue(command.payload, for: char, type: writeType)
        onLog?(.tx, "[RAW \(channel.shortLabel)] \(command.summary) | hex=\(command.payload.hexString)")
    }

    private func drainTxQueue() {
        guard !waitingAck && !sendingChunked else { return }
        guard !pendingFrames.isEmpty else { return }
        guard let peripheral = activePeripheral,
              peripheral.state == .connected,
              let txChar = txCharacteristic ?? channelCharacteristics[.fe95Data0052] else {
            pendingFrames.removeAll()
            return
        }

        let cmd = pendingFrames.removeFirst()
        let maxWrite = max(20, min(509, peripheral.maximumWriteValueLength(for: .withoutResponse)))

        // 1. 明文单帧（握手 Step 1 & Step 2）：00 00 02 02 + plainProtobuf
        if !cmd.requiresEncryption {
            var packet = Data([0x00, 0x00, 0x02, 0x02])
            packet.append(cmd.payload)
            waitingAck = true
            scheduleAckTimeout(context: cmd.summary, delay: 1.0)
            peripheral.writeValue(packet, for: txChar, type: .withoutResponse)
            onLog?(.tx, "[FE95/0052 明文L1] \(cmd.summary) (\(packet.count)B)")
            return
        }

        // 2. AES-128-CCM 加密业务帧（encryptedIndex 从 1 递增）
        guard let keys = sessionKeys else {
            deferredEncryptedFrames.insert(cmd, at: 0)
            return
        }

        let idx = encryptedIndex
        guard let encrypted = XiaomiCrypto.encryptPayload(cmd.payload, keys: keys, index: UInt32(idx)) else {
            onLog?(.warn, "AES-128-CCM 加密失败：\(cmd.summary)")
            drainTxQueue()
            return
        }
        encryptedIndex &+= 1

        if encrypted.count + 6 <= maxWrite {
            var packet = Data([
                0x00, 0x00, 0x02, 0x01,
                UInt8(idx & 0xFF),
                UInt8((idx >> 8) & 0xFF)
            ])
            packet.append(encrypted)
            waitingAck = true
            scheduleAckTimeout(context: cmd.summary, delay: 1.0)
            peripheral.writeValue(packet, for: txChar, type: .withoutResponse)
            onLog?(.tx, "[FE95/0052 加密#\(idx)] \(cmd.summary) (\(packet.count)B)")
        } else {
            var stream = Data([UInt8(idx & 0xFF), UInt8((idx >> 8) & 0xFF)])
            stream.append(encrypted)
            let chunkPayloadSize = max(18, maxWrite - 2)
            let totalChunks = UInt16((stream.count + chunkPayloadSize - 1) / chunkPayloadSize)

            currentTxChunkStream = stream
            currentTxChunkPayloadSize = chunkPayloadSize
            sendingChunked = true

            let startReq = Data([
                0x00, 0x00, 0x00, 0x01,
                UInt8(totalChunks & 0xFF),
                UInt8((totalChunks >> 8) & 0xFF)
            ])
            scheduleAckTimeout(context: "\(cmd.summary) [分片请求 \(totalChunks)片]", delay: 1.5)
            peripheral.writeValue(startReq, for: txChar, type: .withoutResponse)
            onLog?(.tx, "[FE95/0052 分片起始#\(idx)] \(cmd.summary) (\(stream.count)B / \(totalChunks)片)")
        }
    }

    private func sendTxChunks(indices: [Int]? = nil) {
        guard let stream = currentTxChunkStream,
              let peripheral = activePeripheral,
              peripheral.state == .connected,
              let txChar = txCharacteristic ?? channelCharacteristics[.fe95Data0052] else {
            sendingChunked = false
            currentTxChunkStream = nil
            drainTxQueue()
            return
        }

        let chunkSize = currentTxChunkPayloadSize
        let totalCount = (stream.count + chunkSize - 1) / chunkSize
        let targetOneBasedIndices = indices ?? Array(1...max(1, totalCount))

        scheduleAckTimeout(context: "分片传输等待 00 00 01 00", delay: 2.0)

        for oneBased in targetOneBasedIndices {
            let zeroIdx = oneBased - 1
            guard zeroIdx >= 0 else { continue }
            let start = zeroIdx * chunkSize
            guard start < stream.count else { continue }
            let end = min(start + chunkSize, stream.count)
            let cU16 = UInt16(oneBased)
            var pkt = Data([UInt8(cU16 & 0xFF), UInt8((cU16 >> 8) & 0xFF)])
            pkt.append(stream.subdata(in: start..<end))
            peripheral.writeValue(pkt, for: txChar, type: .withoutResponse)
        }
    }

    private func scheduleAckTimeout(context: String, delay: TimeInterval) {
        cancelAckTimeout()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if self.waitingAck || self.sendingChunked {
                self.onLog?(.warn, "L1 ACK 超时 (\(String(format: "%.1f", delay))s) 自动放行下一帧：\(context)")
                self.waitingAck = false
                self.sendingChunked = false
                self.currentTxChunkStream = nil
                self.drainTxQueue()
            }
        }
        ackTimeoutWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func cancelAckTimeout() {
        ackTimeoutWorkItem?.cancel()
        ackTimeoutWorkItem = nil
    }

    // MARK: - L1 RX Missing-Chunk NACK Recovery (`00 00 01 05 <missing_u16_le...>`)

    private func scheduleRxChunkTimeout(on peripheral: CBPeripheral) {
        cancelRxChunkTimeout()
        let work = DispatchWorkItem { [weak self, weak peripheral] in
            guard let self, let peripheral, peripheral.state == .connected else { return }
            guard self.rxExpectedChunks > 0 else { return }
            let missing = (1...self.rxExpectedChunks).filter { self.rxChunks[$0] == nil }
            guard !missing.isEmpty else { return }

            if self.rxMissingRetryCount >= 3 {
                self.onLog?(.warn, "[FE95/0051] 分片重传已达上限，放弃本轮未完成分片 (\(self.rxChunks.count)/\(self.rxExpectedChunks))")
                self.rxExpectedChunks = 0
                self.rxChunks.removeAll()
                self.rxMissingRetryCount = 0
                return
            }

            self.rxMissingRetryCount += 1
            let maxWrite = max(20, min(244, peripheral.maximumWriteValueLength(for: .withoutResponse)))
            let maxCount = max(1, (maxWrite - 4) / 2)
            var nack = Data([0x00, 0x00, 0x01, 0x05])
            for m in missing.prefix(maxCount) {
                let u = UInt16(m)
                nack.append(contentsOf: [UInt8(u & 0xFF), UInt8((u >> 8) & 0xFF)])
            }
            self.writeAckToCharacteristic(nack, char: self.rxCharacteristic, on: peripheral)
            self.onLog?(.info, "[FE95/0051] 请求手表重传缺失分片 (\(missing.count)片): \(missing.prefix(8))")
            self.scheduleRxChunkTimeout(on: peripheral)
        }
        rxChunkTimeoutWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: work)
    }

    private func cancelRxChunkTimeout() {
        rxChunkTimeoutWorkItem?.cancel()
        rxChunkTimeoutWorkItem = nil
    }

    // MARK: - L1 RX State Machine (`0052` ACKs & `0051` Commands/Chunks)

    private func handleTxChannelNotification(_ data: Data) {
        let bytes = [UInt8](data)
        guard bytes.count >= 4 else { return }
        let chunkId = UInt16(bytes[0]) | (UInt16(bytes[1]) << 8)
        guard chunkId == 0 else { return }

        switch bytes[2] {
        case 0x03:
            cancelAckTimeout()
            waitingAck = false
            if bytes[3] != 0 {
                onLog?(.warn, "[FE95/0052] 收到单包 NACK (code=\(bytes[3]))")
            }
            drainTxQueue()

        case 0x01:
            let subtype = bytes[3]
            switch subtype {
            case 0x01:
                sendTxChunks(indices: nil)
            case 0x00:
                cancelAckTimeout()
                sendingChunked = false
                currentTxChunkStream = nil
                drainTxQueue()
            case 0x05:
                var missing: [Int] = []
                var pos = 4
                while pos + 1 < bytes.count {
                    let c = Int(UInt16(bytes[pos]) | (UInt16(bytes[pos + 1]) << 8))
                    missing.append(c)
                    pos += 2
                }
                if !missing.isEmpty {
                    onLog?(.info, "[FE95/0052] 重传缺失分片: \(missing)")
                    sendTxChunks(indices: missing)
                }
            default:
                cancelAckTimeout()
                sendingChunked = false
                currentTxChunkStream = nil
                drainTxQueue()
            }

        default:
            break
        }
    }

    private func handleRxChannelNotification(_ data: Data, on peripheral: CBPeripheral) {
        let bytes = [UInt8](data)
        guard bytes.count >= 3 else { return }
        let chunkId = UInt16(bytes[0]) | (UInt16(bytes[1]) << 8)

        if chunkId == 0 {
            let frameType = bytes[2]
            switch frameType {
            case 0x02:
                guard bytes.count >= 4 else { return }
                writeAckToCharacteristic(Self.singlePacketAck, char: rxCharacteristic, on: peripheral)

                let encFlag = bytes[3]
                let rawPayload = data.subdata(in: 4..<data.count)
                if encFlag == 0x01 {
                    guard let keys = sessionKeys else {
                        onLog?(.info, "[FE95/0051] 收到旧会话加密推送 (\(rawPayload.count)B)，准备握手同步密钥")
                        scheduleAutoHandshakeIfReady(delay: 0.2)
                        return
                    }
                    guard let plain = XiaomiCrypto.decryptPayload(rawPayload, keys: keys) else {
                        onLog?(.warn, "[FE95/0051] AES-CCM 标签校验未通过（可能后台官方 App 刷新过会话），自动重握手恢复")
                        triggerAutoRehandshakeIfNeeded(reason: "0051 单包解密 MAC 不匹配")
                        return
                    }
                    handleDecryptedWatchCommand(plain)
                } else {
                    handleDecryptedWatchCommand(rawPayload)
                }

            case 0x00:
                guard bytes.count >= 6 else { return }
                rxExpectedEncrypted = (bytes[3] == 0x01)
                rxExpectedChunks = Int(UInt16(bytes[4]) | (UInt16(bytes[5]) << 8))
                rxChunks.removeAll(keepingCapacity: true)
                rxMissingRetryCount = 0
                writeAckToCharacteristic(Self.chunkStartAck, char: rxCharacteristic, on: peripheral)
                scheduleRxChunkTimeout(on: peripheral)
                onLog?(.rx, "[FE95/0051] 开始接收多包数据: 共 \(rxExpectedChunks) 片 (encrypted=\(rxExpectedEncrypted))")

            default:
                break
            }
        } else {
            let idx = Int(chunkId)
            guard rxExpectedChunks > 0, idx <= rxExpectedChunks else { return }
            rxChunks[idx] = data.subdata(in: 2..<data.count)
            scheduleRxChunkTimeout(on: peripheral)

            if rxChunks.count == rxExpectedChunks {
                cancelRxChunkTimeout()
                writeAckToCharacteristic(Self.chunkEndAck, char: rxCharacteristic, on: peripheral)

                var fullPayload = Data()
                for i in 1...rxExpectedChunks {
                    if let part = rxChunks[i] {
                        fullPayload.append(part)
                    }
                }
                let wasEncrypted = rxExpectedEncrypted
                let totalCount = rxExpectedChunks
                rxExpectedChunks = 0
                rxChunks.removeAll()
                rxMissingRetryCount = 0

                if wasEncrypted {
                    guard let keys = sessionKeys,
                          let plain = XiaomiCrypto.decryptPayload(fullPayload, keys: keys) else {
                        onLog?(.warn, "[FE95/0051] 多包分片 (\(totalCount)片/\(fullPayload.count)B) 解密失败，自动重握手恢复")
                        triggerAutoRehandshakeIfNeeded(reason: "0051 分片解密 MAC 不匹配")
                        return
                    }
                    onLog?(.rx, "[FE95/0051] 多包重组解密成功 (\(totalCount)片 -> \(plain.count)B)")
                    handleDecryptedWatchCommand(plain)
                } else {
                    handleDecryptedWatchCommand(fullPayload)
                }
            }
        }
    }

    private func handleActivityChannelNotification(_ data: Data, on peripheral: CBPeripheral) {
        let bytes = [UInt8](data)
        guard bytes.count >= 3 else { return }
        let chunkId = UInt16(bytes[0]) | (UInt16(bytes[1]) << 8)

        if chunkId == 0 {
            if bytes[2] == 0x02 {
                writeAckToCharacteristic(Self.singlePacketAck, char: activityCharacteristic, on: peripheral)
            } else if bytes[2] == 0x00 && bytes.count >= 6 {
                actExpectedChunks = Int(UInt16(bytes[4]) | (UInt16(bytes[5]) << 8))
                actReceivedCount = 0
                writeAckToCharacteristic(Self.chunkStartAck, char: activityCharacteristic, on: peripheral)
            }
        } else if actExpectedChunks > 0 {
            actReceivedCount += 1
            if actReceivedCount >= actExpectedChunks {
                writeAckToCharacteristic(Self.chunkEndAck, char: activityCharacteristic, on: peripheral)
                onLog?(.rx, "[FE95/0053] 已确认接收 \(actExpectedChunks) 片运动明细记录")
                actExpectedChunks = 0
                actReceivedCount = 0
            }
        }
    }

    private func writeAckToCharacteristic(_ ack: Data, char: CBCharacteristic?, on peripheral: CBPeripheral) {
        guard let char else { return }
        let writeType: CBCharacteristicWriteType = char.properties.contains(.writeWithoutResponse) ? .withoutResponse : .withResponse
        peripheral.writeValue(ack, for: char, type: writeType)
    }

    // MARK: - Decrypted Command Processing & Auto Full Init

    private func handleDecryptedWatchCommand(_ plainData: Data) {
        onIncomingPayload?(plainData)
        let event = XiaomiWearProtocol.parseIncomingCommand(plainData)

        switch event {
        case .authWatchNonce(let watchNonce, let watchHmac):
            guard let hexKey = KeychainStore.loadAuthKey(),
                  let keyData = KeychainStore.hexToData(hexKey),
                  let phoneNonce = pendingPhoneNonce else {
                onLog?(.warn, "[AUTH] 收到手表挑战但本地缺少密钥或 Nonce")
                connectionPhase = .connected
                return
            }

            let derived = XiaomiCrypto.deriveSessionKeys(
                authKey: keyData,
                phoneNonce: phoneNonce,
                watchNonce: watchNonce
            )
            guard XiaomiCrypto.verifyWatchHmac(
                keys: derived,
                phoneNonce: phoneNonce,
                watchNonce: watchNonce,
                watchHmac: watchHmac
            ) else {
                onLog?(.warn, "[AUTH] 手表 HMAC 校验失败！请确认填入的是当前 Redmi Watch 2 的 32 位 Auth Key")
                connectionPhase = .connected
                onParsedEvent?(event)
                return
            }

            sessionKeys = derived
            guard let step2 = XiaomiWearProtocol.buildAuthAppConfirm(
                keys: derived,
                phoneNonce: phoneNonce,
                watchNonce: watchNonce
            ) else {
                onLog?(.warn, "[AUTH] 构造 Step 2 AppConfirm 失败")
                connectionPhase = .connected
                return
            }

            onLog?(.rx, "[AUTH] Step 1 手表 HMAC 验证通过，下发 Step 2 AppConfirm (1,27)…")
            pendingFrames.insert(step2, at: 0)
            drainTxQueue()

        case .authConfirmed(let status):
            // 严格对齐 XiaomiCharacteristicV1.reset()：认证确认后重置 L1 发送锁并从 encryptedIndex = 1 起算
            cancelAckTimeout()
            waitingAck = false
            sendingChunked = false
            currentTxChunkStream = nil
            isAuthenticated = true
            encryptedIndex = 1
            connectionPhase = .authenticated
            onLog?(.rx, "[AUTH] miwear-auth 双向加密认证成功 (status=\(status ?? 1))！正在初始化通知/表盘/电量…")

            // 1) 先下发轻量级系统查询、解锁通知亮屏（含放行通用通知与高德导航类别）及真表表盘列表请求 (4,0)
            let initSuite: [K65CommandFrame] = [
                XiaomiWearProtocol.buildDeviceInfoQuery(),
                XiaomiWearProtocol.buildBatteryQuery(),
                XiaomiWearProtocol.buildBasicDeviceStateQuery(),
                XiaomiWearProtocol.buildUnlockWatchNotificationSettings(),
                XiaomiWearProtocol.buildScreenOnNotifications(true),
                XiaomiWearProtocol.buildEnableWatchAppType(0, label: "通用通知"),
                XiaomiWearProtocol.buildEnableWatchAppType(19, label: "高德骑行导航"),
                XiaomiWearProtocol.buildWatchfaceListQuery(),
                XiaomiWearProtocol.buildCurrentTimeSync()
            ]
            pendingFrames.append(contentsOf: initSuite)
            if !deferredEncryptedFrames.isEmpty {
                pendingFrames.append(contentsOf: deferredEncryptedFrames)
                deferredEncryptedFrames.removeAll()
            }
            drainTxQueue()

            // 2) 延迟 0.6s 再启动每秒推送的 (8,45) 实时步数/心率流，避免打断 (4,0) 多包表盘列表回传！
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                guard let self, self.isAuthenticated else { return }
                self.sendCommand(XiaomiWearProtocol.buildRealTimeStatsEnable(true))
            }

            onAuthenticated?()
            onParsedEvent?(event)

        case .battery(let level, let isCharging):
            if let isCharging {
                hardwareInfo.isCharging = isCharging
            }
            onLog?(.rx, "[电量 2,1] \(level)%\(hardwareInfo.isCharging ? " (充电中)" : "")")
            onParsedEvent?(event)

        case .deviceInfo(let serial, let firmware, let model):
            if !serial.isEmpty { hardwareInfo.serialNumber = serial }
            if !firmware.isEmpty { hardwareInfo.firmwareVersion = firmware }
            if !model.isEmpty { hardwareInfo.modelCode = model }
            let maskedSN = serial.count >= 8 ? "\(serial.prefix(4))…\(serial.suffix(4))" : serial
            onLog?(.rx, "[固件 2,2] model=\(model) fw=\(firmware) sn=\(maskedSN)")
            onParsedEvent?(event)

        case .basicDeviceState(let isCharging, let batteryLevel, let isWorn, _):
            hardwareInfo.isCharging = isCharging
            hardwareInfo.isWorn = isWorn
            onLog?(.rx, "[状态 2,78] 充电=\(isCharging) 佩戴=\(isWorn) 电量=\(batteryLevel.map(String.init) ?? "-")")
            if (batteryLevel ?? 0) <= 0 {
                sendCommand(XiaomiWearProtocol.buildBatteryQuery())
            }
            onParsedEvent?(event)

        case .deviceStateChanged(let chargingState, let wearingState, _):
            if let cs = chargingState { hardwareInfo.isCharging = (cs == 1) }
            if let ws = wearingState { hardwareInfo.isWorn = (ws == 1) }
            onLog?(.rx, "[事件 2,79] 充电状态变更=\(chargingState ?? -1) 佩戴状态=\(wearingState ?? -1)，刷新精确电量")
            sendCommand(XiaomiWearProtocol.buildBatteryQuery())
            onParsedEvent?(event)

        case .watchfaceList(let items):
            installedWatchfaces = items
            let activeName = items.first(where: \.isActive)?.displayTitle ?? "无"
            onLog?(.rx, "[表盘 4,0] 读取到 \(items.count) 款真表表盘（当前激活：\(activeName)）")
            onParsedEvent?(event)

        case .watchfaceSetAck(let ack):
            onLog?(.rx, "[表盘 4,1] 切换真表表盘成功 (ack=\(ack))")
            onParsedEvent?(event)

        case .realTimeStats(let steps, let calories, let heartRate, let standingHours, _):
            onLog?(.rx, "[实时流] 步数=\(steps ?? -1) 热量=\(calories ?? -1)kcal 心率=\(heartRate ?? -1)bpm 站立=\(standingHours ?? -1)h")
            onParsedEvent?(event)

        case .callControlFromWatch(let subtype):
            onLog?(.rx, "[手表挂断/静音 7,\(subtype)] 用户已在手表屏幕停止寻表提醒")
            onParsedEvent?(event)

        case .ignoredNotificationIconQuery:
            break

        case .findPhoneRequest(let start):
            onLog?(.rx, "[手表找手机 2,17] start=\(start)")
            onParsedEvent?(event)

        case .other(let type, let subtype, let status, let summary):
            onLog?(.rx, "[PB (\(type),\(subtype)) status=\(status.map(String.init) ?? "-")] \(summary)")
            onParsedEvent?(event)
        }
    }

    private func scheduleAutoHandshakeIfReady(delay: TimeInterval = 0.3) {
        guard !autoHandshakeScheduled else { return }
        guard txCharacteristic != nil && rxCharacteristic != nil else { return }
        guard KeychainStore.loadAuthKey() != nil else { return }
        autoHandshakeScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            guard self.activePeripheral?.state == .connected else { return }
            if !self.isAuthenticated && self.connectionPhase != .authenticating {
                self.startEncryptedHandshake(isAutoRecovery: false)
            }
        }
    }

    // MARK: - Cleanup & Helpers

    private func clearLiveChannels() {
        cancelAckTimeout()
        cancelRxChunkTimeout()
        channelCharacteristics.removeAll()
        safeReadCharacteristics.removeAll()
        availableWriteChannels.removeAll()
        hasWriteCharacteristic = false
        txCharacteristic = nil
        rxCharacteristic = nil
        activityCharacteristic = nil
        uploadCharacteristic = nil
        rxNotifyEnabled = false
        txNotifyEnabled = false
        autoHandshakeScheduled = false
        isAuthenticated = false
        sessionKeys = nil
        pendingPhoneNonce = nil
        encryptedIndex = 1
        pendingFrames.removeAll()
        deferredEncryptedFrames.removeAll()
        waitingAck = false
        sendingChunked = false
        currentTxChunkStream = nil
        rxExpectedChunks = 0
        rxChunks.removeAll()
        rxMissingRetryCount = 0
        actExpectedChunks = 0
        actReceivedCount = 0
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

// MARK: - CBCentralManagerDelegate

extension WatchBLEManager: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        DispatchQueue.main.async {
            self.bluetoothState = central.state
            self.onLog?(.info, "CoreBluetooth 状态: \(self.stateDescription(central.state))")
            if central.state == .poweredOn {
                // 启动时若已有 32 位 Auth Key 且手表连在系统蓝牙，自动零断连连接并完成加密握手！
                _ = self.retrieveSystemConnectedWatches(autoConnectIfKeyPresent: true)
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
            self.onLog?(.rx, "蓝牙连接建立: \(peripheral.name ?? "Redmi Watch 2")，开始发现 FE95 / 180A 服务…")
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

// MARK: - CBPeripheralDelegate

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

            if service.uuid == K65UUID.xiaomiService {
                switch char.uuid {
                case K65UUID.miVersion:
                    if char.properties.contains(.read) {
                        safeReadCharacteristics.append(char)
                        peripheral.readValue(for: char)
                    }
                case K65UUID.miWearAuthSIG: // 0x0051
                    rxCharacteristic = char
                    registerChannel(.fe95Auth0051, char: char, on: peripheral)
                case K65UUID.miWearDataSIG: // 0x0052
                    txCharacteristic = char
                    registerChannel(.fe95Data0052, char: char, on: peripheral)
                case K65UUID.miWearActivitySIG: // 0x0053
                    activityCharacteristic = char
                    if char.properties.contains(.notify) {
                        peripheral.setNotifyValue(true, for: char)
                        onLog?(.info, "已订阅运动健康分片通道: FE95/0053")
                    }
                case K65UUID.miWearUploadSIG: // 0x0055
                    uploadCharacteristic = char
                    if char.properties.contains(.notify) {
                        peripheral.setNotifyValue(true, for: char)
                    }
                default:
                    break
                }
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        if let error {
            onLog?(.warn, "订阅 Notify 失败 (\(shortUUID(characteristic.uuid))): \(error.localizedDescription)")
            return
        }
        if characteristic.uuid == K65UUID.miWearAuthSIG {
            rxNotifyEnabled = characteristic.isNotifying
        } else if characteristic.uuid == K65UUID.miWearDataSIG {
            txNotifyEnabled = characteristic.isNotifying
        }

        if rxNotifyEnabled && txNotifyEnabled {
            DispatchQueue.main.async {
                self.scheduleAutoHandshakeIfReady(delay: 0.3)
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
                if ordered.contains(.fe95Data0052) {
                    self.selectedWriteChannel = .fe95Data0052
                } else if !ordered.contains(self.selectedWriteChannel), let preferred = ordered.first {
                    self.selectedWriteChannel = preferred
                }
            }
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

        if characteristic.service?.uuid == K65UUID.deviceInfoService {
            DispatchQueue.main.async {
                switch characteristic.uuid {
                case K65UUID.devInfoManufacturer:
                    let text = XiaomiWearProtocol.sanitizeDeviceInfoString(value, maxLength: 32)
                    self.hardwareInfo.manufacturer = text
                    self.onLog?(.rx, "[180A/2A29] 厂商: \(text)")
                case K65UUID.devInfoSerialNumber:
                    let sn = XiaomiWearProtocol.sanitizeDeviceInfoString(value, maxLength: 20)
                    let masked = sn.count >= 8 ? "\(sn.prefix(4))…\(sn.suffix(4))" : sn
                    if self.hardwareInfo.serialNumber == nil {
                        self.hardwareInfo.serialNumber = sn
                    }
                    self.onLog?(.rx, "[180A/2A25] SN(安全截断): \(masked)")
                case K65UUID.devInfoFirmwareRev:
                    let ver = XiaomiWearProtocol.sanitizeDeviceInfoString(value, maxLength: 20)
                    self.hardwareInfo.bleStackRevision = ver
                    self.onLog?(.rx, "[180A/2A26] BLE 协议栈: \(ver)")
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
                self.onLog?(.rx, "[FDAB/0001] Wear SDP: \(value.hexString)")
            }
            return
        }

        if characteristic.uuid == K65UUID.miVersion {
            DispatchQueue.main.async {
                self.hardwareInfo.miServiceVersionHex = value.hexString
                self.onLog?(.rx, "[FE95/0050] Mi Service 版本: \(value.hexString)")
            }
            return
        }

        if characteristic.service?.uuid == K65UUID.xiaomiService {
            DispatchQueue.main.async {
                switch characteristic.uuid {
                case K65UUID.miWearDataSIG:
                    self.handleTxChannelNotification(value)
                case K65UUID.miWearAuthSIG:
                    self.handleRxChannelNotification(value, on: peripheral)
                case K65UUID.miWearActivitySIG:
                    self.handleActivityChannelNotification(value, on: peripheral)
                default:
                    self.onLog?(.rx, "[\(svcShort)/\(charShort)] RAW(\(value.count)B): \(value.hexString)")
                }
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
