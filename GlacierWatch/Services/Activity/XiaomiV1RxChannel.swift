import Foundation

/// 独立可复用的 `XiaomiBleProtocolV1` L1 接收状态机（严禁在 `0051` 与 `0053` 之间共享实例或缓存！）
/// 负责：
/// - 单包 `00 00 02 <enc>` 接收、严格校验加密标志、回写 `00 00 03 00` ACK、AES-128-CCM (MAC 严格校验) 解密
/// - 多包 `00 00 00 <enc> <n u16 LE>` 接收、回写 `00 00 01 01`、按 1-based 分片重组、收齐回写 `00 00 01 00`
/// - 幂等忽略重复同内容分片（且不刷新缺片定时器），冲突分片立即中止当前帧
/// - 按分片维度维护缺片重传预算，支持单轮多条流控 NACK，不因 20B MTU 上限耗尽整帧重试次数
/// - 连接代次 `connectionGeneration` 隔离，断连/重置后彻底屏蔽历史定时器回调
/// - 所有状态与定时器均绑定在同一串行队列（默认 `DispatchQueue.main`，与 `CBCentralManager(queue: nil)` 同域）
final class XiaomiV1RxChannel {
    static let singlePacketAck = Data([0x00, 0x00, 0x03, 0x00])
    static let chunkStartAck   = Data([0x00, 0x00, 0x01, 0x01])
    static let chunkEndAck     = Data([0x00, 0x00, 0x01, 0x00])

    let channelLabel: String
    var requireEncryption: Bool
    let missingChunkTimeout: TimeInterval
    let maxMissingRetries: Int
    let maxChunksLimit: Int
    let maxPayloadBytes: Int
    let queue: DispatchQueue

    var onWriteAck: ((Data) -> Void)?
    var onDecryptedMessage: ((Data, UInt64) -> Void)?
    var onAuthFailure: ((String) -> Void)?
    var onFrameAborted: ((String) -> Void)?
    var onLog: ((BLELogEntry.Direction, String) -> Void)?
    var maxWriteLengthProvider: (() -> Int)?

    private(set) var connectionGeneration: UInt64 = 0
    private var frameGeneration: UInt64 = 0
    private var expectedEncrypted: Bool = true
    private var expectedChunks: Int = 0
    private var chunks: [Int: Data] = [:]
    private var chunkRetryCounts: [Int: Int] = [:]
    private var accumulatedBytes: Int = 0
    private var timeoutWorkItem: DispatchWorkItem?

    init(
        channelLabel: String,
        requireEncryption: Bool = true,
        missingChunkTimeout: TimeInterval = 1.8,
        maxMissingRetries: Int = 3,
        maxChunksLimit: Int = 2048,
        maxPayloadBytes: Int = 512 * 1024,
        queue: DispatchQueue = .main
    ) {
        self.channelLabel = channelLabel
        self.requireEncryption = requireEncryption
        self.missingChunkTimeout = missingChunkTimeout
        self.maxMissingRetries = maxMissingRetries
        self.maxChunksLimit = maxChunksLimit
        self.maxPayloadBytes = maxPayloadBytes
        self.queue = queue
    }

    func reset(incrementGeneration: Bool = true) {
        cancelTimeout()
        if incrementGeneration {
            connectionGeneration &+= 1
        }
        frameGeneration &+= 1
        expectedEncrypted = true
        expectedChunks = 0
        chunks.removeAll(keepingCapacity: false)
        chunkRetryCounts.removeAll(keepingCapacity: false)
        accumulatedBytes = 0
    }

    /// 中止当前 L1 多包帧缓存与缺片定时器（用于 L2 单文件超时/重试边界同步，不递增连接代次）
    func abortCurrentFrame(reason: String? = nil) {
        let hadActive = expectedChunks > 0 || !chunks.isEmpty
        clearCurrentTransfer()
        if hadActive, let reason {
            onLog?(.info, "[\(channelLabel)] 已中止当前 L1 帧：\(reason)")
        }
    }

    func receive(packet data: Data, sessionKeys: XiaomiCrypto.SessionKeys?) {
        let bytes = [UInt8](data)
        guard bytes.count >= 3 else { return }
        let chunkId = UInt16(bytes[0]) | (UInt16(bytes[1]) << 8)

        if chunkId == 0 {
            let frameType = bytes[2]
            switch frameType {
            case 0x02:
                // 单包载荷：00 00 02 <encFlag> <payload>
                guard bytes.count >= 4 else { return }
                guard let encrypted = parseEncryptionFlag(bytes[3]) else {
                    onLog?(.warn, String(format: "[%@] 拒绝非法单包加密标志 0x%02X", channelLabel, bytes[3]))
                    onFrameAborted?("非法加密标志")
                    return
                }
                if !encrypted && requireEncryption {
                    onLog?(.warn, "[\(channelLabel)] 拒绝未加密明文单包（该通道强制要求 AES-CCM）")
                    onFrameAborted?("拒绝明文降级")
                    return
                }
                onWriteAck?(Self.singlePacketAck)
                let rawPayload = Data(bytes[4..<bytes.count])
                deliverAssembled(rawPayload, encrypted: encrypted, chunkCount: 1, sessionKeys: sessionKeys)

            case 0x00:
                // 多包开始：00 00 00 <encFlag> <total u16 LE>
                guard bytes.count >= 6 else { return }
                guard let encrypted = parseEncryptionFlag(bytes[3]) else {
                    onLog?(.warn, String(format: "[%@] 拒绝非法多包加密标志 0x%02X", channelLabel, bytes[3]))
                    clearCurrentTransfer()
                    onFrameAborted?("非法加密标志")
                    return
                }
                if !encrypted && requireEncryption {
                    onLog?(.warn, "[\(channelLabel)] 拒绝未加密明文多包（该通道强制要求 AES-CCM）")
                    clearCurrentTransfer()
                    onFrameAborted?("拒绝明文降级")
                    return
                }
                let count = Int(UInt16(bytes[4]) | (UInt16(bytes[5]) << 8))
                guard count > 0, count <= maxChunksLimit else {
                    onLog?(.warn, "[\(channelLabel)] 拒绝异常 L1 多包头: chunks=\(count)")
                    clearCurrentTransfer()
                    onFrameAborted?("异常多包片数")
                    return
                }
                frameGeneration &+= 1
                expectedEncrypted = encrypted
                expectedChunks = count
                chunks.removeAll(keepingCapacity: true)
                chunkRetryCounts.removeAll(keepingCapacity: true)
                accumulatedBytes = 0
                onWriteAck?(Self.chunkStartAck)
                scheduleMissingChunkTimeout()

            default:
                break
            }
        } else {
            let idx = Int(chunkId)
            guard expectedChunks > 0, idx >= 1, idx <= expectedChunks else { return }
            let slice = Data(bytes[2..<bytes.count])

            if let existing = chunks[idx] {
                if existing == slice {
                    // 幂等忽略重复分片，且绝不刷新缺片超时定时器
                    return
                } else {
                    onLog?(.warn, "[\(channelLabel)] L1 分片 #\(idx) 内容冲突，中止当前帧")
                    clearCurrentTransfer()
                    onFrameAborted?("L1 分片 #\(idx) 冲突")
                    return
                }
            }

            let nextBytes = accumulatedBytes + slice.count
            guard nextBytes <= maxPayloadBytes else {
                onLog?(.warn, "[\(channelLabel)] L1 缓冲超过安全上限 (\(nextBytes)B)，中止当前帧")
                clearCurrentTransfer()
                onFrameAborted?("L1 缓冲超限")
                return
            }

            chunks[idx] = slice
            chunkRetryCounts[idx] = nil
            accumulatedBytes = nextBytes
            scheduleMissingChunkTimeout()

            if chunks.count == expectedChunks {
                cancelTimeout()
                onWriteAck?(Self.chunkEndAck)

                var fullPayload = Data(capacity: accumulatedBytes)
                for i in 1...expectedChunks {
                    if let part = chunks[i] {
                        fullPayload.append(part)
                    }
                }
                let wasEncrypted = expectedEncrypted
                let totalCount = expectedChunks
                clearCurrentTransfer()
                deliverAssembled(fullPayload, encrypted: wasEncrypted, chunkCount: totalCount, sessionKeys: sessionKeys)
            }
        }
    }

    private func parseEncryptionFlag(_ raw: UInt8) -> Bool? {
        switch raw {
        case 0x01: return true
        // XiaomiBleProtocolV1: 单包明文握手帧 (authWatchNonce / authConfirmed) 使用 0x02 (00 00 02 02)，多包明文使用 0x00；
        // 0053 与认证后的 0051 因 requireEncryption == true 仍严格拒绝任何明文降级！
        case 0x00, 0x02: return false
        default: return nil
        }
    }

    private func deliverAssembled(
        _ rawPayload: Data,
        encrypted: Bool,
        chunkCount: Int,
        sessionKeys: XiaomiCrypto.SessionKeys?
    ) {
        let gen = connectionGeneration
        if encrypted {
            guard let keys = sessionKeys else {
                onLog?(.warn, "[\(channelLabel)] 收到加密数据 (\(rawPayload.count)B) 但当前无会话密钥，丢弃")
                onAuthFailure?("\(channelLabel) 缺少会话密钥")
                return
            }
            // 严格开启 checkMac: true，MAC 不通过绝不透传给上层 L2
            guard let plain = XiaomiCrypto.decryptPayload(rawPayload, keys: keys, checkMac: true) else {
                onLog?(.warn, "[\(channelLabel)] AES-128-CCM MAC 校验失败 (\(chunkCount)片/\(rawPayload.count)B)，已丢弃")
                onAuthFailure?("\(channelLabel) 解密 MAC 不匹配")
                return
            }
            onDecryptedMessage?(plain, gen)
        } else {
            onDecryptedMessage?(rawPayload, gen)
        }
    }

    private func clearCurrentTransfer() {
        cancelTimeout()
        frameGeneration &+= 1
        expectedChunks = 0
        chunks.removeAll(keepingCapacity: false)
        chunkRetryCounts.removeAll(keepingCapacity: false)
        accumulatedBytes = 0
    }

    private func scheduleMissingChunkTimeout() {
        cancelTimeout()
        let connGen = connectionGeneration
        let frmGen = frameGeneration
        let work = DispatchWorkItem { [weak self] in
            guard let self,
                  self.connectionGeneration == connGen,
                  self.frameGeneration == frmGen,
                  self.expectedChunks > 0 else { return }

            let missing = (1...self.expectedChunks).filter { self.chunks[$0] == nil }
            guard !missing.isEmpty else { return }

            // 按分片检查重试上限：只有某个缺片已被实际请求满 maxMissingRetries 次仍未收到才中止整帧
            if let exhausted = missing.first(where: { (self.chunkRetryCounts[$0] ?? 0) >= self.maxMissingRetries }) {
                self.onLog?(.warn, "[\(self.channelLabel)] L1 缺片 #\(exhausted) 重传已达上限 (\(self.chunks.count)/\(self.expectedChunks))，丢弃本帧")
                self.clearCurrentTransfer()
                self.onFrameAborted?("L1 缺片 #\(exhausted) 重传耗尽")
                return
            }

            // 按 MTU 容量切分多条受流控约束的 NACK（每轮最多发 4 条，优先覆盖重试次数最少的缺片，绝不饿死大序号缺片）
            let maxWrite = max(20, min(244, self.maxWriteLengthProvider?() ?? 20))
            let maxPerNack = max(1, (maxWrite - 4) / 2)
            let prioritized = missing.sorted { lhs, rhs in
                let cL = self.chunkRetryCounts[lhs] ?? 0
                let cR = self.chunkRetryCounts[rhs] ?? 0
                return cL != cR ? cL < cR : lhs < rhs
            }
            let maxNacksPerTick = 4
            let batchSlice = Array(prioritized.prefix(maxPerNack * maxNacksPerTick))
            var offset = 0
            var nackPacketCount = 0
            while offset < batchSlice.count {
                let end = min(batchSlice.count, offset + maxPerNack)
                let group = batchSlice[offset..<end]
                var nack = Data([0x00, 0x00, 0x01, 0x05])
                for m in group {
                    let u = UInt16(m)
                    nack.append(contentsOf: [UInt8(u & 0xFF), UInt8((u >> 8) & 0xFF)])
                    self.chunkRetryCounts[m, default: 0] += 1
                }
                self.onWriteAck?(nack)
                nackPacketCount += 1
                offset = end
            }

            self.onLog?(.info, "[\(self.channelLabel)] 请求重传缺失 L1 分片 (\(batchSlice.count)/\(missing.count)片, \(nackPacketCount)包): \(batchSlice.prefix(8))")
            self.scheduleMissingChunkTimeout()
        }
        timeoutWorkItem = work
        queue.asyncAfter(deadline: .now() + missingChunkTimeout, execute: work)
    }

    private func cancelTimeout() {
        timeoutWorkItem?.cancel()
        timeoutWorkItem = nil
    }
}
