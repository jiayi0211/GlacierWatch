import Foundation
import CryptoKit

/// Xiaomi miwear-auth 认证辅助（使用 Apple CryptoKit HMAC-SHA256 / HKDF）
/// 说明：具体 L1 加密参数（AES-CCM nonce / salt）待与 K65 真机 HCI 抓包（T-02）逐字段确认，
/// 当前模块提供标准 HMAC 校验与会话密钥派生骨架，方便在协议实验室直接联调验证。
enum XiaomiCrypto {
    struct SessionKeys {
        let appKey: Data
        let watchKey: Data
        let appIV: Data
        let watchIV: Data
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

    /// 按 Xiaomi Wear HKDF-SHA256 常规约定派生 64 字节会话材料（appKey/watchKey/appIV/watchIV）
    static func deriveSessionKeys(authKey: Data, phoneNonce: Data, watchNonce: Data) -> SessionKeys {
        var salt = Data()
        salt.append(phoneNonce)
        salt.append(watchNonce)
        let info = Data("miwear-auth".utf8)

        let derived = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: authKey),
            salt: salt,
            info: info,
            outputByteCount: 64
        )
        let raw = derived.withUnsafeBytes { Data($0) }
        return SessionKeys(
            appKey: raw.subdata(in: 0..<16),
            watchKey: raw.subdata(in: 16..<32),
            appIV: raw.subdata(in: 32..<48),
            watchIV: raw.subdata(in: 48..<64)
        )
    }
}
