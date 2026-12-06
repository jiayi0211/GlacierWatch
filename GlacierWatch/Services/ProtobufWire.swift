import Foundation

/// 零外部依赖的轻量 Protobuf Wire 编解码器（用于 Xiaomi WearPacket 封包与真机抓包解析）
struct ProtobufWriter {
    private(set) var data = Data()

    mutating func writeVarint(field: UInt32, value: UInt64) {
        appendVarint((UInt64(field) << 3) | 0)
        appendVarint(value)
    }

    mutating func writeInt(field: UInt32, value: Int) {
        writeVarint(field: field, value: UInt64(bitPattern: Int64(value)))
    }

    mutating func writeUInt32(field: UInt32, value: UInt32) {
        writeVarint(field: field, value: UInt64(value))
    }

    /// Protobuf sint32 ZigZag 编码（用于 WeatherUnitValue.value 温度与 TimeZone 偏移）
    mutating func writeSint32(field: UInt32, value: Int32) {
        let zigzag = UInt32(bitPattern: (value << 1) ^ (value >> 31))
        writeVarint(field: field, value: UInt64(zigzag))
    }

    mutating func writeBool(field: UInt32, value: Bool) {
        writeVarint(field: field, value: value ? 1 : 0)
    }

    mutating func writeString(field: UInt32, value: String) {
        writeBytes(field: field, value: Data(value.utf8))
    }

    mutating func writeBytes(field: UInt32, value: Data) {
        appendVarint((UInt64(field) << 3) | 2)
        appendVarint(UInt64(value.count))
        data.append(value)
    }

    mutating func writeMessage(field: UInt32, build: (inout ProtobufWriter) -> Void) {
        var nested = ProtobufWriter()
        build(&nested)
        writeBytes(field: field, value: nested.data)
    }

    mutating func writeFloat(field: UInt32, value: Float) {
        appendVarint((UInt64(field) << 3) | 5)
        var bits = value.bitPattern.littleEndian
        withUnsafeBytes(of: &bits) { data.append(contentsOf: $0) }
    }

    private mutating func appendVarint(_ value: UInt64) {
        var v = value
        while true {
            if (v & ~0x7F) == 0 {
                data.append(UInt8(v))
                return
            } else {
                data.append(UInt8((v & 0x7F) | 0x80))
                v >>= 7
            }
        }
    }
}

struct ProtobufField {
    let fieldNumber: UInt32
    let wireType: UInt8
    let varintValue: UInt64?
    let bytesValue: Data?
}

extension Array where Element == ProtobufField {
    func uint32(_ field: UInt32) -> UInt32? {
        guard let v = first(where: { $0.fieldNumber == field })?.varintValue else { return nil }
        return UInt32(truncatingIfNeeded: v)
    }

    func int(_ field: UInt32) -> Int? {
        guard let v = first(where: { $0.fieldNumber == field })?.varintValue else { return nil }
        return Int(truncatingIfNeeded: Int64(bitPattern: v))
    }

    func bool(_ field: UInt32) -> Bool? {
        guard let v = first(where: { $0.fieldNumber == field })?.varintValue else { return nil }
        return v != 0
    }

    func bytes(_ field: UInt32) -> Data? {
        first(where: { $0.fieldNumber == field && $0.wireType == 2 })?.bytesValue
    }

    func string(_ field: UInt32) -> String? {
        guard let d = bytes(field) else { return nil }
        return String(data: d, encoding: .utf8)
    }

    func nested(_ field: UInt32) -> [ProtobufField]? {
        guard let d = bytes(field) else { return nil }
        return ProtobufReader.parseFields(from: d)
    }

    func allNested(_ field: UInt32) -> [[ProtobufField]] {
        filter { $0.fieldNumber == field && $0.wireType == 2 }.compactMap { item in
            guard let d = item.bytesValue else { return nil }
            return ProtobufReader.parseFields(from: d)
        }
    }
}

enum ProtobufReader {
    static func parseFields(from data: Data) -> [ProtobufField] {
        var fields: [ProtobufField] = []
        var offset = 0
        let bytes = [UInt8](data)

        while offset < bytes.count {
            guard let tag = readVarint(bytes, &offset) else { break }
            let fieldNumber = UInt32(tag >> 3)
            let wireType = UInt8(tag & 0x07)

            switch wireType {
            case 0:
                guard let val = readVarint(bytes, &offset) else { return fields }
                fields.append(ProtobufField(fieldNumber: fieldNumber, wireType: 0, varintValue: val, bytesValue: nil))
            case 1:
                guard offset + 8 <= bytes.count else { return fields }
                let slice = Data(bytes[offset..<(offset + 8)])
                offset += 8
                fields.append(ProtobufField(fieldNumber: fieldNumber, wireType: 1, varintValue: nil, bytesValue: slice))
            case 2:
                guard let lenU64 = readVarint(bytes, &offset) else { return fields }
                let len = Int(lenU64)
                guard len >= 0, offset + len <= bytes.count else { return fields }
                let slice = Data(bytes[offset..<(offset + len)])
                offset += len
                fields.append(ProtobufField(fieldNumber: fieldNumber, wireType: 2, varintValue: nil, bytesValue: slice))
            case 5:
                guard offset + 4 <= bytes.count else { return fields }
                let slice = Data(bytes[offset..<(offset + 4)])
                offset += 4
                fields.append(ProtobufField(fieldNumber: fieldNumber, wireType: 5, varintValue: nil, bytesValue: slice))
            default:
                return fields
            }
        }
        return fields
    }

    private static func readVarint(_ bytes: [UInt8], _ offset: inout Int) -> UInt64? {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        while offset < bytes.count && shift < 64 {
            let b = bytes[offset]
            offset += 1
            result |= UInt64(b & 0x7F) << shift
            if (b & 0x80) == 0 {
                return result
            }
            shift += 7
        }
        return nil
    }
}

extension Data {
    var hexString: String {
        map { String(format: "%02x", $0) }.joined()
    }
}
