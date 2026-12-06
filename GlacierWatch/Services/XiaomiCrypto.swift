import Foundation
import CryptoKit
import CommonCrypto

/// Xiaomi BleProtocolV1 认证与 AES-128-CCM 加解密引擎（100% 对齐 Redmi Watch 2 `midr.watch.k65` 真机协议）
/// - 会话派生：`PRK = HMAC-SHA256(key: phoneNonce || watchNonce, msg: secretKey16)` -> `HKDF-Expand(PRK, info: "miwear-auth", 64B)`
///   - `[0..<16]`  = `decryptionKey` (Watch -> Phone)
///   - `[16..<32]` = `encryptionKey` (Phone -> Watch)
///   - `[32..<36]` = `decryptionNonce` (4B)
///   - `[36..<40]` = `encryptionNonce` (4B)
/// - 分组密码：RFC 3610 AES-128-CCM（12 字节 Nonce，`q=3`，32-bit / 4 字节认证标签，`AAD=nil`）
enum XiaomiCrypto {
    struct SessionKeys: Equatable {
        let decryptionKey: Data   // 16B: Watch -> Phone
        let encryptionKey: Data   // 16B: Phone -> Watch
        let decryptionNonce: Data // 4B
        let encryptionNonce: Data // 4B
    }

    static func randomNonce(length: Int = 16) -> Data {
        var bytes = [UInt8](repeating: 0, count: length)
        _ = SecRandomCopyBytes(kSecRandomDefault, length, &bytes)
        return Data(bytes)
    }

    static func hmacSHA256(key: Data, message: Data) -> Data {
        let symKey = SymmetricKey(data: key)
        let mac = HMAC<SHA256>.authenticationCode(for: message, using: symKey)
        return Data(mac)
    }

    /// 精确对应 XiaomiAuthService.computeAuthStep3Hmac(secretKey, phoneNonce, watchNonce)
    static func deriveSessionKeys(authKey: Data, phoneNonce: Data, watchNonce: Data) -> SessionKeys {
        let key16 = authKey.count >= 16 ? authKey.prefix(16) : (authKey + Data(repeating: 0, count: max(0, 16 - authKey.count)))
        var salt = Data()
        salt.append(phoneNonce)
        salt.append(watchNonce)

        // Step 1: PRK = HMAC-SHA256(key: phoneNonce + watchNonce, data: secretKey)
        let prk = hmacSHA256(key: salt, message: Data(key16))

        // Step 2: Iterative HMAC-SHA256 Expand with "miwear-auth" + counter (1, 2)
        let info = Data("miwear-auth".utf8)
        var output = Data()
        var prev = Data()
        var counter: UInt8 = 1
        while output.count < 64 {
            var msg = Data()
            msg.append(prev)
            msg.append(info)
            msg.append(counter)
            prev = hmacSHA256(key: prk, message: msg)
            output.append(prev)
            counter &+= 1
        }

        return SessionKeys(
            decryptionKey: output.subdata(in: 0..<16),
            encryptionKey: output.subdata(in: 16..<32),
            decryptionNonce: output.subdata(in: 32..<36),
            encryptionNonce: output.subdata(in: 36..<40)
        )
    }

    static func verifyWatchHmac(keys: SessionKeys, phoneNonce: Data, watchNonce: Data, watchHmac: Data) -> Bool {
        var combined = Data()
        combined.append(watchNonce)
        combined.append(phoneNonce)
        let expected = hmacSHA256(key: keys.decryptionKey, message: combined)
        return expected == watchHmac
    }

    static func computeAppConfirmHmac(keys: SessionKeys, phoneNonce: Data, watchNonce: Data) -> Data {
        var combined = Data()
        combined.append(phoneNonce)
        combined.append(watchNonce)
        return hmacSHA256(key: keys.encryptionKey, message: combined)
    }

    // MARK: - Phone -> Watch AES-128-CCM Encrypt (12B Nonce = encNonce4 + 0x00000000 + uint32_le(index))

    static func encryptPayload(_ plaintext: Data, keys: SessionKeys, index: UInt32) -> Data? {
        var nonce = Data(capacity: 12)
        nonce.append(keys.encryptionNonce)
        var zero: UInt32 = 0
        var idxLE = index.littleEndian
        withUnsafeBytes(of: &zero) { nonce.append(contentsOf: $0) }
        withUnsafeBytes(of: &idxLE) { nonce.append(contentsOf: $0) }
        return aes128CCMEncrypt(key: keys.encryptionKey, nonce12: nonce, plaintext: plaintext)
    }

    // MARK: - Watch -> Phone AES-128-CCM Decrypt (12B Nonce = decNonce4 + 0x00000000 + 0x00000000)

    static func decryptPayload(_ cipherAndTag: Data, keys: SessionKeys, checkMac: Bool = true) -> Data? {
        var nonce = Data(capacity: 12)
        nonce.append(keys.decryptionNonce)
        nonce.append(contentsOf: [0, 0, 0, 0, 0, 0, 0, 0])
        return aes128CCMDecrypt(key: keys.decryptionKey, nonce12: nonce, cipherAndTag: cipherAndTag, checkMac: checkMac)
    }

    // MARK: - Pure CommonCrypto RFC 3610 AES-128-CCM (q = 3, t = 4, AAD = empty)

    static func aes128CCMEncrypt(key: Data, nonce12: Data, plaintext: Data) -> Data? {
        guard key.count == 16, nonce12.count == 12 else { return nil }
        let pt = [UInt8](plaintext)
        let nonce = [UInt8](nonce12)
        let n = pt.count

        // B_0: flags = 0x0A (no AAD, M'=(4-2)/2=1 -> 1<<3=8, L'=3-1=2 -> 8|2=10)
        var b0 = [UInt8](repeating: 0, count: 16)
        b0[0] = 0x0A
        for i in 0..<12 { b0[1 + i] = nonce[i] }
        b0[13] = UInt8((n >> 16) & 0xFF)
        b0[14] = UInt8((n >> 8) & 0xFF)
        b0[15] = UInt8(n & 0xFF)

        guard var x = aes128ECBEncryptBlock(key: key, block16: b0) else { return nil }
        var offset = 0
        while offset < n {
            let end = min(offset + 16, n)
            var blk = [UInt8](repeating: 0, count: 16)
            for i in 0..<(end - offset) {
                blk[i] = x[i] ^ pt[offset + i]
            }
            for i in (end - offset)..<16 {
                blk[i] = x[i]
            }
            guard let nextX = aes128ECBEncryptBlock(key: key, block16: blk) else { return nil }
            x = nextX
            offset += 16
        }
        let plainTag = Array(x[0..<4])

        // CTR S_0 for tag encryption (flags = L' = 0x02, counter = 0)
        guard let s0 = ctrKeystreamBlock(key: key, nonce: nonce, counter: 0) else { return nil }
        var encTag = [UInt8](repeating: 0, count: 4)
        for i in 0..<4 { encTag[i] = plainTag[i] ^ s0[i] }

        // CTR S_1..S_m for payload encryption
        var out = [UInt8](repeating: 0, count: n + 4)
        var blockIdx = 1
        offset = 0
        while offset < n {
            guard let sj = ctrKeystreamBlock(key: key, nonce: nonce, counter: blockIdx) else { return nil }
            let chunkLen = min(16, n - offset)
            for i in 0..<chunkLen {
                out[offset + i] = pt[offset + i] ^ sj[i]
            }
            offset += 16
            blockIdx += 1
        }
        for i in 0..<4 { out[n + i] = encTag[i] }
        return Data(out)
    }

    static func aes128CCMDecrypt(key: Data, nonce12: Data, cipherAndTag: Data, checkMac: Bool = true) -> Data? {
        guard key.count == 16, nonce12.count == 12, cipherAndTag.count >= 4 else { return nil }
        let input = [UInt8](cipherAndTag)
        let nonce = [UInt8](nonce12)
        let n = input.count - 4
        let encTag = Array(input[n..<(n + 4)])

        // Decrypt ciphertext with CTR S_1..S_m
        var pt = [UInt8](repeating: 0, count: n)
        var blockIdx = 1
        var offset = 0
        while offset < n {
            guard let sj = ctrKeystreamBlock(key: key, nonce: nonce, counter: blockIdx) else { return nil }
            let chunkLen = min(16, n - offset)
            for i in 0..<chunkLen {
                pt[offset + i] = input[offset + i] ^ sj[i]
            }
            offset += 16
            blockIdx += 1
        }

        if checkMac {
            guard let s0 = ctrKeystreamBlock(key: key, nonce: nonce, counter: 0) else { return nil }
            var expectedPlainTag = [UInt8](repeating: 0, count: 4)
            for i in 0..<4 { expectedPlainTag[i] = encTag[i] ^ s0[i] }

            var b0 = [UInt8](repeating: 0, count: 16)
            b0[0] = 0x0A
            for i in 0..<12 { b0[1 + i] = nonce[i] }
            b0[13] = UInt8((n >> 16) & 0xFF)
            b0[14] = UInt8((n >> 8) & 0xFF)
            b0[15] = UInt8(n & 0xFF)

            guard var x = aes128ECBEncryptBlock(key: key, block16: b0) else { return nil }
            offset = 0
            while offset < n {
                let end = min(offset + 16, n)
                var blk = [UInt8](repeating: 0, count: 16)
                for i in 0..<(end - offset) {
                    blk[i] = x[i] ^ pt[offset + i]
                }
                for i in (end - offset)..<16 {
                    blk[i] = x[i]
                }
                guard let nextX = aes128ECBEncryptBlock(key: key, block16: blk) else { return nil }
                x = nextX
                offset += 16
            }
            for i in 0..<4 {
                if x[i] != expectedPlainTag[i] {
                    return nil
                }
            }
        }

        return Data(pt)
    }

    private static func ctrKeystreamBlock(key: Data, nonce: [UInt8], counter: Int) -> [UInt8]? {
        var a = [UInt8](repeating: 0, count: 16)
        a[0] = 0x02
        for i in 0..<12 { a[1 + i] = nonce[i] }
        a[13] = UInt8((counter >> 16) & 0xFF)
        a[14] = UInt8((counter >> 8) & 0xFF)
        a[15] = UInt8(counter & 0xFF)
        return aes128ECBEncryptBlock(key: key, block16: a)
    }

    private static func aes128ECBEncryptBlock(key: Data, block16: [UInt8]) -> [UInt8]? {
        var out = [UInt8](repeating: 0, count: 16)
        var numBytesEncrypted: size_t = 0
        let status = key.withUnsafeBytes { keyPtr in
            block16.withUnsafeBytes { inPtr in
                CCCrypt(
                    CCOperation(kCCEncrypt),
                    CCAlgorithm(kCCAlgorithmAES),
                    CCOptions(kCCOptionECBMode),
                    keyPtr.baseAddress,
                    kCCKeySizeAES128,
                    nil,
                    inPtr.baseAddress,
                    16,
                    &out,
                    16,
                    &numBytesEncrypted
                )
            }
        }
        guard status == kCCSuccess, numBytesEncrypted == 16 else { return nil }
        return out
    }
}
