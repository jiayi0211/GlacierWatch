import Foundation
import CoreGraphics
import ImageIO
import UIKit

/// Redmi Watch 2 (`midr.watch.k65`, 320×360 AMOLED) 原生 `5A A5 34 12` 表盘编译器
/// 严格对齐开源实机验证工具 `Mino260806/miwtool`（支持 Redmi Watch 2 China / Lite / Poco Watch）
/// 及官方表盘样本 `Simple-X` (`65130020`) / `Astronaut` (`65130095`) 二进制布局：
/// - 0x00..0x03: `5A A5 34 12`
/// - 0x10..0x1F: `01 07 00 00 00 00 01 00 00 00 00 00 01 00 00 00`
/// - 0x20..0x23 & 0xAC..0xAF: `previewOffset` (u32 LE, 178×200 静态图块)
/// - 0x28..0x67: `face_id` (64B null-padded 纯 ASCII 数字 ID)
/// - 0x68..0xA7: `name` (64B null-padded UTF-8 名称)
/// - 0xB0..0xFF: 80B 属性计数与索引表起始偏移描述区
/// - 0x100..: 按 `(propertyType, propertyIndex)` 排序的 16B 索引项表 + 属性载荷区 + 预览图块
/// - 图像编码: `color_profile = 0x07` (整帧 RGB565 Big-Endian 平面 + 8-bit Alpha 平面，非预乘色彩还原)
/// - 同源字模预览：预览图直接复用同一份 `ComponentSpec` 字模帧，并经与编码器一致的 RGB565 量化还原后按真实坐标合成
enum K65WatchfaceTheme: String, CaseIterable, Identifiable, Codable, Sendable {
    case glacierFrost = "冰川极简"
    case obsidianTelemetry = "暗曜体征"
    case auroraPolar = "极光薄暮"
    case alpineAmber = "雪峰琥珀"
    case customPhoto = "相册写真"

    var id: String { rawValue }

    var subtitle: String {
        switch self {
        case .glacierFrost: return "纯黑省电 · 冰川蓝光环"
        case .obsidianTelemetry: return "高精度体征仪表盘"
        case .auroraPolar: return "极光青绿 · 清晰大号读数"
        case .alpineAmber: return "强光高对比 · 户外琥珀"
        case .customPhoto: return "自定义照片 · 智能护眼暗角"
        }
    }

    var defaultAccentHex: String {
        switch self {
        case .glacierFrost: return "#38BDF8"
        case .obsidianTelemetry: return "#F8FAFC"
        case .auroraPolar: return "#34D399"
        case .alpineAmber: return "#F59E0B"
        case .customPhoto: return "#F8FAFC"
        }
    }
}

enum K65WatchfaceLayout: String, CaseIterable, Identifiable, Codable, Sendable {
    case stackedHero = "双行大字"
    case classicHorizontal = "经典横排"
    case photoMinimalTop = "写真留白"

    var id: String { rawValue }
}

struct K65WatchfaceAccentPreset: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let hex: String

    static let presets: [K65WatchfaceAccentPreset] = [
        .init(id: "ice", name: "冰川蓝", hex: "#38BDF8"),
        .init(id: "snow", name: "极地白", hex: "#F8FAFC"),
        .init(id: "mint", name: "极光绿", hex: "#34D399"),
        .init(id: "amber", name: "雪峰橙", hex: "#F59E0B"),
        .init(id: "coral", name: "心率红", hex: "#FB7185"),
        .init(id: "lavender", name: "冰晶紫", hex: "#A78BFA")
    ]
}

struct K65WatchfaceConfig: Equatable, Codable, Sendable {
    var name: String = "Glacier Ice"
    var faceID: String = "659100001"
    var theme: K65WatchfaceTheme = .glacierFrost
    var layout: K65WatchfaceLayout = .stackedHero
    var accentHex: String = "#38BDF8"
    var showDateAndWeekday: Bool = true
    var showSteps: Bool = true
    var showHeartRate: Bool = true
    var showBattery: Bool = true
    var photoDimming: Double = 0.34
}

struct K65CompiledWatchface: Sendable {
    let faceID: String
    let name: String
    let binaryData: Data
    let previewPNGData: Data
    let componentCount: Int
    let byteCount: Int

    var formattedSizeText: String {
        String(format: "%.0f KB", Double(byteCount) / 1024.0)
    }
}

enum K65WatchfaceCompilerError: LocalizedError {
    case invalidFaceID
    case invalidPhotoData
    case invalidComponent(String)
    case invalidImageSpec(String)
    case outOfBoundsCoordinate(String)
    case propertyIndexOverflow
    case graphicsContextFailed
    case cancelled
    case binaryTooLarge(Int)
    case selfVerificationFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidFaceID:
            return "表盘 ID 必须为 7–12 位纯 ASCII 数字 (0–9)"
        case .invalidPhotoData:
            return "照片解码失败，请换一张清晰的 JPG/PNG/HEIC 图片"
        case .invalidComponent(let msg):
            return "表盘组件配置非法：\(msg)"
        case .invalidImageSpec(let msg):
            return "图像帧规格非法：\(msg)"
        case .outOfBoundsCoordinate(let msg):
            return "组件坐标超出 320×360 屏幕安全边界：\(msg)"
        case .propertyIndexOverflow:
            return "组件属性数量超过单字节索引上限 (255)"
        case .graphicsContextFailed:
            return "表盘图形渲染上下文创建失败"
        case .cancelled:
            return "编译任务已取消"
        case .binaryTooLarge(let bytes):
            return "编译后的表盘体积过大 (\(bytes / 1024) KB)，超出 K65 推荐上限 (1.4 MB)"
        case .selfVerificationFailed(let reason):
            return "表盘二进制结构自检未通过：\(reason)"
        }
    }
}

// MARK: - Low-Level K65 `5A A5 34 12` Binary Packer & Structural Verifier

enum K65WatchfaceBinaryFormat {
    static let canvasWidth: Int = 320
    static let canvasHeight: Int = 360
    static let previewWidth: Int = 178
    static let previewHeight: Int = 200
    /// 基于实机样本（Simple-X 1.20MB / Multifunction 1.39MB）设定的安全体积预算
    static let maxSafeBinaryBytes: Int = 1_450_000

    static let magicBytes: [UInt8] = [0x5A, 0xA5, 0x34, 0x12]
    static let k65MetadataBytes: [UInt8] = [
        0x01, 0x07, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00
    ]

    enum WidgetCategory: UInt8, Sendable {
        case time      = 0x11
        case day       = 0x12
        case steps     = 0x21
        case heartRate = 0x22
        case calories  = 0x23
        case weather   = 0x31
        case battery   = 0x41
    }

    enum WidgetSubtype: UInt8, Sendable {
        case normalOrHour  = 0x08
        case minuteOrMonth = 0x10
        case secondOrDay   = 0x18
        case dayOfWeek     = 0x20
    }

    enum WidgetFormat: UInt8, Sendable {
        case image         = 0x00
        case decimal2Digit = 0x02
        case decimal3Digit = 0x03
        case decimal4Digit = 0x04
        case decimal5Digit = 0x05

        var maxDigitSlots: Int {
            switch self {
            case .image: return 1
            case .decimal2Digit: return 2
            case .decimal3Digit: return 3
            case .decimal4Digit: return 4
            case .decimal5Digit: return 5
            }
        }
    }

    enum CoordinateType: UInt8, Sendable {
        case nes  = 0x10
        case nss  = 0x11
        case ncs  = 0x12
        case nss0 = 0x15
        case ncs0 = 0x16
        case ss   = 0x20
    }

    struct RawRGBAImage: Sendable {
        let width: Int
        let height: Int
        /// 严格非预乘 RGBA8888 字节数组，长度必须严格等于 `width * height * 4`
        let rgba: [UInt8]

        func validate(label: String) throws {
            guard width > 0, height > 0, width <= canvasWidth, height <= canvasHeight else {
                throw K65WatchfaceCompilerError.invalidImageSpec("\(label) 尺寸越界 (\(width)x\(height))")
            }
            let (px, ov1) = width.multipliedReportingOverflow(by: height)
            let (expectedBytes, ov2) = px.multipliedReportingOverflow(by: 4)
            guard !ov1, !ov2, rgba.count == expectedBytes else {
                throw K65WatchfaceCompilerError.invalidImageSpec("\(label) RGBA 字节数不匹配 (got=\(rgba.count), expected=\(expectedBytes))")
            }
        }
    }

    struct WidgetSpec: Sendable {
        let category: WidgetCategory
        let subtype: WidgetSubtype
        let format: WidgetFormat
        let coordinateType: CoordinateType
    }

    struct ComponentSpec: Sendable {
        let x: Int
        let y: Int
        let staticImage: RawRGBAImage?
        let dynamicFrames: [RawRGBAImage]
        let widget: WidgetSpec?
        /// 预览合成使用的示例帧索引列表（确保预览图与真机字模 100% 同源）
        let previewSampleFrameIndices: [Int]
    }

    /// 严格校验原始表盘 ID：必须为 7–12 位纯 ASCII 数字 (`0x30...0x39`)，绝不静默过滤修正
    static func validateASCIIFaceID(_ raw: String) throws -> String {
        let utf8 = Array(raw.utf8)
        guard (7...12).contains(utf8.count), utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) else {
            throw K65WatchfaceCompilerError.invalidFaceID
        }
        return raw
    }

    /// 将一张或多张校验通过的 RGBA8888 图像编码为 K65 `0x07` (RGB565 Big-Endian + 8-bit Alpha) 块
    static func encodeImagePropertyBlock(frames: [RawRGBAImage], isDynamic: Bool) throws -> Data {
        guard !frames.isEmpty else {
            throw K65WatchfaceCompilerError.invalidImageSpec("图像帧数组为空")
        }
        if !isDynamic {
            guard frames.count == 1 else {
                throw K65WatchfaceCompilerError.invalidImageSpec("静态图像块仅允许包含 1 帧 (got=\(frames.count))")
            }
        } else {
            guard frames.count <= 255 else {
                throw K65WatchfaceCompilerError.invalidImageSpec("动态帧数超过 255 (\(frames.count))")
            }
        }
        let w = frames[0].width
        let h = frames[0].height
        for (idx, frame) in frames.enumerated() {
            try frame.validate(label: "frame[\(idx)]")
            guard frame.width == w && frame.height == h else {
                throw K65WatchfaceCompilerError.invalidImageSpec("动态帧尺寸不一致 (frame[\(idx)]=\(frame.width)x\(frame.height) != \(w)x\(h))")
            }
        }

        let (wh, ov1) = w.multipliedReportingOverflow(by: h)
        let (whf, ov2) = wh.multipliedReportingOverflow(by: frames.count)
        let (pixelPayloadBytes, ov3) = whf.multipliedReportingOverflow(by: 3)
        guard !ov1, !ov2, !ov3, pixelPayloadBytes <= Int(UInt32.max) else {
            throw K65WatchfaceCompilerError.invalidImageSpec("像素字节数溢出")
        }

        let frameCountByte = isDynamic ? UInt8(frames.count) : 0
        var out = Data(capacity: 12 + pixelPayloadBytes)
        out.append(0x07) // color_profile: RGB565 big-endian
        out.append(frameCountByte)
        out.append(contentsOf: [0x00, 0x00])
        appendU16LE(&out, UInt16(w))
        appendU16LE(&out, UInt16(h))
        appendU32LE(&out, UInt32(pixelPayloadBytes))

        let pixelCount = wh
        for frame in frames {
            var rgb565Plane = [UInt8](repeating: 0, count: pixelCount * 2)
            var alphaPlane = [UInt8](repeating: 0, count: pixelCount)
            let src = frame.rgba
            for p in 0..<pixelCount {
                let idx = p * 4
                let r = Int(src[idx])
                let g = Int(src[idx + 1])
                let b = Int(src[idx + 2])
                let a = src[idx + 3]

                let r5 = (r * 31 + 127) / 255
                let g6 = (g * 63 + 127) / 255
                let b5 = (b * 31 + 127) / 255
                let rgb565 = UInt16((r5 << 11) | (g6 << 5) | b5)

                rgb565Plane[p * 2]     = UInt8((rgb565 >> 8) & 0xFF)
                rgb565Plane[p * 2 + 1] = UInt8(rgb565 & 0xFF)
                alphaPlane[p]          = a
            }
            out.append(contentsOf: rgb565Plane)
            out.append(contentsOf: alphaPlane)
        }
        return out
    }

    /// 按 `miwtool` 完整偏移表与属性编码顺序组装最终 `.bin` 二进制文件（分配前预估体积 + 全链路越界检查）
    static func packBinary(
        faceID: String,
        name: String,
        previewImage: RawRGBAImage,
        components: [ComponentSpec]
    ) throws -> Data {
        let verifiedID = try validateASCIIFaceID(faceID)
        try previewImage.validate(label: "preview")
        guard previewImage.width == previewWidth && previewImage.height == previewHeight else {
            throw K65WatchfaceCompilerError.invalidImageSpec("预览图必须为 \(previewWidth)x\(previewHeight)")
        }
        guard !components.isEmpty else {
            throw K65WatchfaceCompilerError.invalidComponent("组件列表为空")
        }

        // Step 1: 预先校验所有组件边界、有效性、索引范围及总字节预算（分配前保护）
        var estimatedBytes = 0x100 + 12 + previewImage.width * previewImage.height * 3
        var c0Est = 0, c2Est = 0, c3Est = 0, c7Est = 0

        for (i, comp) in components.enumerated() {
            let hasStatic = (comp.staticImage != nil)
            let hasDynamic = !comp.dynamicFrames.isEmpty
            guard hasStatic || hasDynamic else {
                throw K65WatchfaceCompilerError.invalidComponent("组件 #\(i) 既无静态图也无动态帧")
            }
            if hasDynamic && comp.widget == nil {
                throw K65WatchfaceCompilerError.invalidComponent("组件 #\(i) 含动态帧但缺少 WidgetSpec")
            }
            guard comp.x >= 0 && comp.y >= 0 && comp.x < canvasWidth && comp.y < canvasHeight else {
                throw K65WatchfaceCompilerError.outOfBoundsCoordinate("组件 #\(i) 坐标 (\(comp.x), \(comp.y)) 非法")
            }

            if let st = comp.staticImage {
                try st.validate(label: "comp[\(i)].static")
                if !hasDynamic {
                    guard comp.x + st.width <= canvasWidth && comp.y + st.height <= canvasHeight else {
                        throw K65WatchfaceCompilerError.outOfBoundsCoordinate("静态组件 #\(i) 越界 (\(comp.x)+\(st.width), \(comp.y)+\(st.height))")
                    }
                }
                c2Est += 1
                estimatedBytes += 0x10 + 12 + st.width * st.height * 3
            }

            if hasDynamic, let widget = comp.widget {
                guard comp.dynamicFrames.count <= 255 else {
                    throw K65WatchfaceCompilerError.invalidImageSpec("组件 #\(i) 动态帧数超过 255 (\(comp.dynamicFrames.count))")
                }
                // 严格校验当前编译器支持的 Widget 帧数与次静态图组合契约
                if widget.format == .image {
                    guard comp.staticImage == nil else {
                        throw K65WatchfaceCompilerError.invalidComponent("组件 #\(i) 为 .image 类型 (16B Widget)，不支持附带次静态图后缀")
                    }
                    if widget.category == .day && widget.subtype == .dayOfWeek {
                        guard comp.dynamicFrames.count == 7 else {
                            throw K65WatchfaceCompilerError.invalidComponent("组件 #\(i) 星期选择器必须严格包含 7 帧 (got=\(comp.dynamicFrames.count))")
                        }
                    }
                } else {
                    guard comp.dynamicFrames.count == 10 else {
                        throw K65WatchfaceCompilerError.invalidComponent("组件 #\(i) 十进制数字组件必须严格包含 10 帧 (0..9, got=\(comp.dynamicFrames.count))")
                    }
                }

                let first = comp.dynamicFrames[0]
                for (fIdx, frame) in comp.dynamicFrames.enumerated() {
                    try frame.validate(label: "comp[\(i)].dynamic[\(fIdx)]")
                    guard frame.width == first.width && frame.height == first.height else {
                        throw K65WatchfaceCompilerError.invalidImageSpec("组件 #\(i) 动态帧 #\(fIdx) 尺寸不一致")
                    }
                }
                let slots = widget.format.maxDigitSlots
                let suffixW = comp.staticImage?.width ?? 0
                let totalW = first.width * slots + suffixW
                let maxH = max(first.height, comp.staticImage?.height ?? 0)
                let minX: Int
                let maxX: Int
                switch widget.coordinateType {
                case .nss, .nss0, .ss:
                    minX = comp.x
                    maxX = comp.x + totalW
                case .nes:
                    minX = comp.x - totalW
                    maxX = comp.x
                case .ncs, .ncs0:
                    minX = comp.x - (totalW / 2)
                    maxX = comp.x + ((totalW + 1) / 2)
                }
                guard minX >= 0 && maxX <= canvasWidth && comp.y + maxH <= canvasHeight else {
                    throw K65WatchfaceCompilerError.outOfBoundsCoordinate("动态组件 #\(i) 按对齐模式(\(widget.coordinateType))展开越界 (x=[\(minX)..\(maxX)], y=[\(comp.y)..\(comp.y + maxH)])")
                }
                c3Est += 1
                c7Est += 1
                let (wh, ov1) = first.width.multipliedReportingOverflow(by: first.height)
                let (whf, ov2) = wh.multipliedReportingOverflow(by: comp.dynamicFrames.count)
                let (dynPayload, ov3) = whf.multipliedReportingOverflow(by: 3)
                guard !ov1, !ov2, !ov3 else {
                    throw K65WatchfaceCompilerError.invalidImageSpec("组件 #\(i) 动态帧字节数溢出")
                }
                let (add1, ov4) = estimatedBytes.addingReportingOverflow(0x10 + 12 + dynPayload)
                let (add2, ov5) = add1.addingReportingOverflow(0x10 + (widget.format == .image ? 0x10 : 0x14))
                guard !ov4, !ov5 else {
                    throw K65WatchfaceCompilerError.binaryTooLarge(Int.max)
                }
                estimatedBytes = add2
            }

            c0Est += 1
            estimatedBytes += 0x10 + 0x10
        }

        guard c0Est <= 255 && c2Est <= 255 && c3Est <= 255 && c7Est <= 255 else {
            throw K65WatchfaceCompilerError.propertyIndexOverflow
        }
        guard estimatedBytes <= maxSafeBinaryBytes else {
            throw K65WatchfaceCompilerError.binaryTooLarge(estimatedBytes)
        }

        // Step 2: 正式编码各属性块
        var counter: [UInt8: Int] = [0x0: 0, 0x2: 0, 0x3: 0, 0x7: 0]
        var perComponentProps: [[(type: UInt8, index: Int, payload: Data)]] = []
        perComponentProps.reserveCapacity(components.count)

        for comp in components {
            var encodedProps: [(type: UInt8, index: Int, payload: Data)] = []
            var nextPropType: UInt8? = nil

            func bumpProperty() throws -> UInt8 {
                guard let prevType = nextPropType else { return 0 }
                let idx = counter[prevType, default: 0]
                guard idx <= 255 else { throw K65WatchfaceCompilerError.propertyIndexOverflow }
                counter[prevType] = idx + 1
                return UInt8(idx)
            }

            if let staticImg = comp.staticImage {
                _ = try bumpProperty()
                let block = try encodeImagePropertyBlock(frames: [staticImg], isDynamic: false)
                encodedProps.append((0x2, counter[0x2, default: 0], block))
                nextPropType = 0x2
            }

            if !comp.dynamicFrames.isEmpty, let widget = comp.widget {
                _ = try bumpProperty()
                let dynBlock = try encodeImagePropertyBlock(frames: comp.dynamicFrames, isDynamic: true)
                encodedProps.append((0x3, counter[0x3, default: 0], dynBlock))
                nextPropType = 0x3

                let propIdx = try bumpProperty()
                let bufLen = (widget.format == .image) ? 0x10 : 0x14
                var wbuf = [UInt8](repeating: 0, count: bufLen)
                wbuf[0x0] = widget.subtype.rawValue
                wbuf[0x1] = widget.category.rawValue
                wbuf[0x2] = widget.format.rawValue
                wbuf[0x3] = widget.coordinateType.rawValue
                wbuf[0x8] = propIdx
                wbuf[0xB] = nextPropType ?? 0x3

                if nextPropType == 0x3 && comp.staticImage != nil && bufLen >= 0x14 {
                    let staticIdx = counter[0x2, default: 1] - 1
                    guard staticIdx >= 0 && staticIdx <= 255 else {
                        throw K65WatchfaceCompilerError.propertyIndexOverflow
                    }
                    wbuf[0x10] = UInt8(staticIdx)
                    wbuf[0x13] = 0x02
                }

                encodedProps.append((0x7, counter[0x7, default: 0], Data(wbuf)))
                nextPropType = 0x7
            }

            let linkedIdx = try bumpProperty()
            var p0 = [UInt8](repeating: 0, count: 0x10)
            p0[0x0] = linkedIdx
            p0[0x3] = nextPropType ?? 0
            let ux = UInt16(comp.x)
            let uy = UInt16(comp.y)
            p0[0x4] = UInt8(ux & 0xFF)
            p0[0x5] = UInt8((ux >> 8) & 0xFF)
            p0[0x6] = UInt8(uy & 0xFF)
            p0[0x7] = UInt8((uy >> 8) & 0xFF)
            encodedProps.append((0x0, counter[0x0, default: 0], Data(p0)))
            counter[0x0, default: 0] += 1

            encodedProps.sort { lhs, rhs in
                func rank(_ t: UInt8) -> UInt8 {
                    if t == 0x2 { return 0x3 }
                    if t == 0x3 { return 0x2 }
                    return t
                }
                let rL = rank(lhs.type), rR = rank(rhs.type)
                return rL != rR ? rL < rR : lhs.index < rhs.index
            }
            perComponentProps.append(encodedProps)
        }

        let previewBlock = try encodeImagePropertyBlock(frames: [previewImage], isDynamic: false)

        let c0 = counter[0x0, default: 0]
        let c2 = counter[0x2, default: 0]
        let c3 = counter[0x3, default: 0]
        let c7 = counter[0x7, default: 0]
        let totalEntries = c0 + c2 + c3 + c7
        let offsetsTableBytes = totalEntries * 0x10
        let dataStartOffset = 0x100 + offsetsTableBytes

        var payloadBlob = Data()
        var offsetRecords: [(type: UInt8, index: Int, offset: UInt32, size: UInt32)] = []
        offsetRecords.reserveCapacity(totalEntries)

        for propList in perComponentProps {
            for prop in propList {
                let absOffset = UInt32(dataStartOffset + payloadBlob.count)
                offsetRecords.append((prop.type, prop.index, absOffset, UInt32(prop.payload.count)))
                payloadBlob.append(prop.payload)
            }
        }

        let previewOffset = UInt32(dataStartOffset + payloadBlob.count)
        payloadBlob.append(previewBlock)

        var header = [UInt8](repeating: 0, count: 0x100)
        for i in 0..<4 { header[i] = magicBytes[i] }
        for i in 0..<16 { header[0x10 + i] = k65MetadataBytes[i] }
        writeU32LE(&header, at: 0x20, value: previewOffset)
        writeU32LE(&header, at: 0xAC, value: previewOffset)

        for (i, b) in verifiedID.utf8.enumerated() { header[0x28 + i] = b }

        let cleanName = truncateUTF8(name.trimmingCharacters(in: .whitespacesAndNewlines), maxBytes: 40)
        let finalName = cleanName.isEmpty ? "Glacier" : cleanName
        for (i, b) in finalName.utf8.enumerated() { header[0x68 + i] = b }

        let descBytes = buildOffsetsDescription(c0: c0, c2: c2, c3: c3, c7: c7)
        for (i, b) in descBytes.enumerated() { header[0xB0 + i] = b }

        offsetRecords.sort { lhs, rhs in
            if lhs.type != rhs.type { return lhs.type < rhs.type }
            return lhs.index < rhs.index
        }
        var offsetsTable = Data(capacity: offsetsTableBytes)
        for rec in offsetRecords {
            appendU16LE(&offsetsTable, UInt16(rec.index))
            offsetsTable.append(0x00)
            appendU16LE(&offsetsTable, UInt16(rec.type))
            offsetsTable.append(contentsOf: [0x00, 0x00, 0x00])
            appendU32LE(&offsetsTable, rec.offset)
            appendU32LE(&offsetsTable, rec.size)
        }

        var finalData = Data(capacity: header.count + offsetsTable.count + payloadBlob.count)
        finalData.append(contentsOf: header)
        finalData.append(offsetsTable)
        finalData.append(payloadBlob)

        if finalData.count > maxSafeBinaryBytes {
            throw K65WatchfaceCompilerError.binaryTooLarge(finalData.count)
        }

        // 针对本编译器生成子集的独立二进制结构验证器（覆盖魔数、描述表、索引排序/连续性、载荷无重叠、全部属性链与 Widget 语义约束）
        try verifyGeneratedBinaryStructure(finalData, expectedFaceID: verifiedID)
        return finalData
    }

    /// 针对本编译器所生成 K65 子集（`0->2` 与 `0->7->3(+可选2)`）的独立结构验证器：
    /// 逐项校验文件头、80B 描述区 10 槽位、16B 索引表 `(type, index)` 严格升序与 `0..<count` 连续性、
    /// 全部属性载荷区间无重叠、非零图像尺寸与载荷精确字节数、全部属性链接与 Widget 语义相容性。
    /// （注：本验证器面向本编译器输出子集，不包含第三方表盘指针遮罩 `7->2` 扩展路径）
    static func verifyGeneratedBinaryStructure(_ data: Data, expectedFaceID: String) throws {
        let b = [UInt8](data)
        guard b.count >= 0x100 else {
            throw K65WatchfaceCompilerError.selfVerificationFailed("文件长度不足 256B")
        }
        guard Array(b[0..<4]) == magicBytes else {
            throw K65WatchfaceCompilerError.selfVerificationFailed("缺少 5A A5 34 12 魔数")
        }
        guard Array(b[0x10..<0x20]) == k65MetadataBytes else {
            throw K65WatchfaceCompilerError.selfVerificationFailed("0x10..0x1F K65 元数据区异常")
        }

        func readU16LE(_ off: Int) -> Int {
            Int(UInt16(b[off]) | (UInt16(b[off + 1]) << 8))
        }
        func readU32LE(_ off: Int) -> Int {
            Int(UInt32(b[off])
                | (UInt32(b[off + 1]) << 8)
                | (UInt32(b[off + 2]) << 16)
                | (UInt32(b[off + 3]) << 24))
        }

        let prev1 = readU32LE(0x20)
        let prev2 = readU32LE(0xAC)
        guard prev1 == prev2, prev1 >= 0x100, prev1 + 12 <= b.count else {
            throw K65WatchfaceCompilerError.selfVerificationFailed("预览图偏移非法 (\(prev1) / \(prev2))")
        }
        let pw = readU16LE(prev1 + 4)
        let ph = readU16LE(prev1 + 6)
        let psz = readU32LE(prev1 + 8)
        guard b[prev1] == 0x07, b[prev1 + 1] == 0, pw == previewWidth, ph == previewHeight, psz == pw * ph * 3, prev1 + 12 + psz == b.count else {
            throw K65WatchfaceCompilerError.selfVerificationFailed("预览图头、静态帧标志或载荷长度异常")
        }

        let idEnd = b[0x28..<0x68].firstIndex(of: 0) ?? 0x68
        let parsedID = String(bytes: b[0x28..<idEnd], encoding: .utf8) ?? ""
        guard parsedID == expectedFaceID else {
            throw K65WatchfaceCompilerError.selfVerificationFailed("表盘 ID 不匹配 (\(parsedID) != \(expectedFaceID))")
        }

        let c0 = readU16LE(0xB0), off0 = readU32LE(0xB4)
        let c1 = readU16LE(0xB8), off1 = readU32LE(0xBC)
        let c2 = readU16LE(0xC0), off2 = readU32LE(0xC4)
        let c3 = readU16LE(0xC8), off3 = readU32LE(0xCC)
        let c4 = readU16LE(0xD0), off4 = readU32LE(0xD4)
        let c5 = readU16LE(0xD8), off5 = readU32LE(0xDC)
        let c6 = readU16LE(0xE0), off6 = readU32LE(0xE4)
        let c7 = readU16LE(0xE8), off7 = readU32LE(0xEC)
        let c8 = readU16LE(0xF0), off8 = readU32LE(0xF4)
        let c9 = readU16LE(0xF8), endOff = readU32LE(0xFC)

        guard off0 == 0x100,
              c1 == 0, off1 == off0 + c0 * 16,
              off2 == off1,
              off3 == off2 + c2 * 16,
              c4 == 0, off4 == off3 + c3 * 16,
              c5 == 0, off5 == off4,
              c6 == 0, off6 == off5,
              off7 == off6,
              c8 == 0, off8 == off7 + c7 * 16,
              c9 == 0, endOff == off8,
              endOff <= prev1 else {
            throw K65WatchfaceCompilerError.selfVerificationFailed("0xB0..0xFF 偏移描述表不一致")
        }

        var props: [Int: [Int: (off: Int, sz: Int)]] = [0: [:], 2: [:], 3: [:], 7: [:]]
        var spans: [(off: Int, end: Int)] = []
        var prevKey: (type: Int, idx: Int)? = nil
        var pos = 0x100
        while pos < endOff {
            let idx = readU16LE(pos)
            let pad = b[pos + 2]
            let pType = readU16LE(pos + 3)
            let doff = readU32LE(pos + 8)
            let dsz = readU32LE(pos + 12)
            guard pad == 0,
                  b[pos + 5] == 0, b[pos + 6] == 0, b[pos + 7] == 0,
                  (pType == 0 || pType == 2 || pType == 3 || pType == 7),
                  idx <= 255,
                  dsz > 0,
                  doff >= endOff,
                  doff + dsz <= prev1 else {
                throw K65WatchfaceCompilerError.selfVerificationFailed("索引项字段或偏移越界 (type=\(pType) idx=\(idx))")
            }
            // 检查索引项严格按 (type, index) 升序排列
            if let last = prevKey {
                guard (pType > last.type) || (pType == last.type && idx > last.idx) else {
                    throw K65WatchfaceCompilerError.selfVerificationFailed("索引表未按 (type, index) 严格升序排列")
                }
            }
            prevKey = (pType, idx)
            props[pType, default: [:]][idx] = (doff, dsz)
            spans.append((doff, doff + dsz))
            pos += 16
        }

        // 检查各类型数量、0..<count 连续性以及载荷区间无重叠且紧贴覆盖 [endOff, prev1)
        let expectedCounts: [(Int, Int)] = [(0, c0), (2, c2), (3, c3), (7, c7)]
        for (pType, expected) in expectedCounts {
            guard let map = props[pType], map.count == expected else {
                throw K65WatchfaceCompilerError.selfVerificationFailed("索引表类型 \(pType) 计数与头部描述不一致")
            }
            for i in 0..<expected {
                guard map[i] != nil else {
                    throw K65WatchfaceCompilerError.selfVerificationFailed("索引表类型 \(pType) 缺少连续序号 #\(i)")
                }
            }
        }

        spans.sort { $0.off < $1.off }
        var cursor = endOff
        for sp in spans {
            guard sp.off == cursor else {
                throw K65WatchfaceCompilerError.selfVerificationFailed("属性载荷区间存在重叠或空洞 (expected=\(cursor) got=\(sp.off))")
            }
            cursor = sp.end
        }
        guard cursor == prev1 else {
            throw K65WatchfaceCompilerError.selfVerificationFailed("属性载荷末尾未对齐预览图偏移 (\(cursor) != \(prev1))")
        }

        // 验证每个图像块 (type 2 & 3) 非零尺寸与载荷长度精确一致
        for (idx, span) in props[2] ?? [:] {
            guard span.sz >= 12 else { throw K65WatchfaceCompilerError.selfVerificationFailed("静态图 #\(idx) 过短") }
            let w = readU16LE(span.off + 4), h = readU16LE(span.off + 6), sz = readU32LE(span.off + 8)
            guard b[span.off] == 0x07, b[span.off + 1] == 0,
                  w > 0, h > 0, w <= canvasWidth, h <= canvasHeight,
                  sz == w * h * 3, span.sz == 12 + sz else {
                throw K65WatchfaceCompilerError.selfVerificationFailed("静态图 #\(idx) 尺寸或载荷长度非法")
            }
        }
        var dynamicFrameCounts: [Int: Int] = [:]
        for (idx, span) in props[3] ?? [:] {
            guard span.sz >= 12 else { throw K65WatchfaceCompilerError.selfVerificationFailed("动态图 #\(idx) 过短") }
            let fc = Int(b[span.off + 1])
            let w = readU16LE(span.off + 4), h = readU16LE(span.off + 6), sz = readU32LE(span.off + 8)
            guard b[span.off] == 0x07, fc >= 1,
                  w > 0, h > 0, w <= canvasWidth, h <= canvasHeight,
                  sz == w * h * fc * 3, span.sz == 12 + sz else {
                throw K65WatchfaceCompilerError.selfVerificationFailed("动态图 #\(idx) 尺寸或载荷长度非法")
            }
            dynamicFrameCounts[idx] = fc
        }

        // 验证每个组件 0 -> 2 或 0 -> 7 -> 3 (+ 可选 2) 链接存在且 Widget 语义相容
        for (idx, span) in props[0] ?? [:] {
            guard span.sz == 0x10 else { throw K65WatchfaceCompilerError.selfVerificationFailed("组件 #\(idx) 长度非 16B") }
            let nextIdx = Int(b[span.off])
            let nextType = Int(b[span.off + 3])
            guard (nextType == 2 || nextType == 7), props[nextType]?[nextIdx] != nil else {
                throw K65WatchfaceCompilerError.selfVerificationFailed("组件 #\(idx) 链接断链 (type=\(nextType) idx=\(nextIdx))")
            }
        }
        for (idx, span) in props[7] ?? [:] {
            guard span.sz == 0x10 || span.sz == 0x14 else {
                throw K65WatchfaceCompilerError.selfVerificationFailed("Widget #\(idx) 长度异常")
            }
            let subRaw = b[span.off]
            let catRaw = b[span.off + 1]
            let fmtRaw = b[span.off + 2]
            let coordRaw = b[span.off + 3]
            guard let _ = WidgetCategory(rawValue: catRaw),
                  let _ = WidgetSubtype(rawValue: subRaw),
                  let fmt = WidgetFormat(rawValue: fmtRaw),
                  CoordinateType(rawValue: coordRaw) != nil else {
                throw K65WatchfaceCompilerError.selfVerificationFailed("Widget #\(idx) 类别、子类型、格式或对齐枚举非法")
            }
            let expectedLen = (fmt == .image) ? 0x10 : 0x14
            guard span.sz == expectedLen else {
                throw K65WatchfaceCompilerError.selfVerificationFailed("Widget #\(idx) 长度与格式不匹配")
            }
            let pIdx = Int(b[span.off + 8])
            let pType = Int(b[span.off + 0xB])
            guard pType == 3, let fc = dynamicFrameCounts[pIdx] else {
                throw K65WatchfaceCompilerError.selfVerificationFailed("Widget #\(idx) 指向动态图断链")
            }
            if fmt == .image {
                if catRaw == WidgetCategory.day.rawValue && subRaw == WidgetSubtype.dayOfWeek.rawValue {
                    guard fc == 7 else {
                        throw K65WatchfaceCompilerError.selfVerificationFailed("Widget #\(idx) 星期选择器帧数非 7")
                    }
                }
            } else {
                guard fc == 10 else {
                    throw K65WatchfaceCompilerError.selfVerificationFailed("Widget #\(idx) 数字组件帧数非 10")
                }
            }
            if span.sz >= 0x14 && b[span.off + 0x13] != 0 {
                guard b[span.off + 0x13] == 0x02 else {
                    throw K65WatchfaceCompilerError.selfVerificationFailed("Widget #\(idx) 次属性类型非 0x02")
                }
                let sIdx = Int(b[span.off + 0x10])
                guard props[2]?[sIdx] != nil else {
                    throw K65WatchfaceCompilerError.selfVerificationFailed("Widget #\(idx) 次静态图断链")
                }
            }
        }
    }

    private static func buildOffsetsDescription(c0: Int, c2: Int, c3: Int, c7: Int) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: 0x50)
        var pos = 0
        func putPair(count: Int, tableOffset: Int) {
            out[pos]     = UInt8(count & 0xFF)
            out[pos + 1] = UInt8((count >> 8) & 0xFF)
            out[pos + 2] = 0
            out[pos + 3] = 0
            out[pos + 4] = UInt8(tableOffset & 0xFF)
            out[pos + 5] = UInt8((tableOffset >> 8) & 0xFF)
            out[pos + 6] = UInt8((tableOffset >> 16) & 0xFF)
            out[pos + 7] = UInt8((tableOffset >> 24) & 0xFF)
            pos += 8
        }

        var off = 0x100
        putPair(count: c0, tableOffset: off)
        off += c0 * 0x10
        putPair(count: 0, tableOffset: off)
        putPair(count: c2, tableOffset: off)
        off += c2 * 0x10
        putPair(count: c3, tableOffset: off)
        off += c3 * 0x10
        putPair(count: 0, tableOffset: off)
        putPair(count: 0, tableOffset: off)
        putPair(count: 0, tableOffset: off)
        putPair(count: c7, tableOffset: off)
        off += c7 * 0x10
        putPair(count: 0, tableOffset: off)
        putPair(count: 0, tableOffset: off)
        return out
    }

    private static func appendU16LE(_ data: inout Data, _ v: UInt16) {
        data.append(UInt8(v & 0xFF))
        data.append(UInt8((v >> 8) & 0xFF))
    }

    private static func appendU32LE(_ data: inout Data, _ v: UInt32) {
        data.append(UInt8(v & 0xFF))
        data.append(UInt8((v >> 8) & 0xFF))
        data.append(UInt8((v >> 16) & 0xFF))
        data.append(UInt8((v >> 24) & 0xFF))
    }

    private static func writeU32LE(_ buf: inout [UInt8], at offset: Int, value: UInt32) {
        buf[offset]     = UInt8(value & 0xFF)
        buf[offset + 1] = UInt8((value >> 8) & 0xFF)
        buf[offset + 2] = UInt8((value >> 16) & 0xFF)
        buf[offset + 3] = UInt8((value >> 24) & 0xFF)
    }

    private static func truncateUTF8(_ string: String, maxBytes: Int) -> String {
        var result = ""
        var count = 0
        for ch in string {
            let bLen = ch.utf8.count
            if count + bLen > maxBytes { break }
            result.append(ch)
            count += bLen
        }
        return result
    }
}

// MARK: - High-Level Glacier Studio Compiler (Single-Source-of-Truth WYSIWYG + ImageIO Downsampling)

enum K65WatchfaceCompiler {

    /// P1-4 修复：使用 ImageIO 在导入阶段按最大边长 720px 直接降采样并应用 EXIF 方向，
    /// 避免 48MP 照片解码触发 192MB 内存峰值！
    static func downsamplePhotoForCanvas(data: Data, maxPixelSize: Int = 720) -> Data? {
        autoreleasepool {
            let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
            guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary) else {
                return nil
            }
            let thumbOptions: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
            ]
            guard let cgThumb = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) else {
                return nil
            }
            return UIImage(cgImage: cgThumb).jpegData(compressionQuality: 0.92)
        }
    }

    /// 渲染 320×360 同源字模预览 PNG：与最终 `.bin` 共享同一套 `buildWatchfaceComponents`，
    /// 先经与编码器一致的 RGB565 量化还原，再按真实坐标做直线 Alpha 合成（同源字模、同坐标、RGB565 量化预览）。
    static func renderPreviewPNG(config: K65WatchfaceConfig, normalizedPhotoData: Data?) -> Data? {
        autoreleasepool {
            guard !Task.isCancelled else { return nil }
            guard let built = try? buildWatchfaceComponents(config: config, normalizedPhotoData: normalizedPhotoData, previewOnly: true),
                  !Task.isCancelled else { return nil }
            guard let compositeRGBA = compositePreviewRGBA(components: built.components),
                  let uiImg = makeUIImage(fromStraightRGBA: compositeRGBA) else { return nil }
            return uiImg.pngData()
        }
    }

    /// 编译生成完整的 Redmi Watch 2 `.bin` 表盘文件（通过内部独立结构验证器 + `XiaomiWearProtocol` 头部回读双重自检）
    static func compile(config: K65WatchfaceConfig, normalizedPhotoData: Data?) throws -> K65CompiledWatchface {
        let verifiedID = try K65WatchfaceBinaryFormat.validateASCIIFaceID(config.faceID)
        if config.theme == .customPhoto && normalizedPhotoData == nil {
            throw K65WatchfaceCompilerError.invalidPhotoData
        }
        if Task.isCancelled { throw K65WatchfaceCompilerError.cancelled }

        let built = try autoreleasepool {
            try buildWatchfaceComponents(config: config, normalizedPhotoData: normalizedPhotoData, previewOnly: false)
        }
        if Task.isCancelled { throw K65WatchfaceCompilerError.cancelled }

        // 使用完全相同的组件与字模合成 320×360 预览，再缩放为 178×200 写入 .bin 预览块
        guard let compositeRGBA = compositePreviewRGBA(components: built.components),
              let previewFullImg = makeUIImage(fromStraightRGBA: compositeRGBA),
              let previewPNG = previewFullImg.pngData(),
              let previewSmallImg = resizeImage(
                previewFullImg,
                to: CGSize(width: K65WatchfaceBinaryFormat.previewWidth, height: K65WatchfaceBinaryFormat.previewHeight)
              ),
              let previewSmallRGBA = extractStraightRGBA(
                from: previewSmallImg,
                width: K65WatchfaceBinaryFormat.previewWidth,
                height: K65WatchfaceBinaryFormat.previewHeight
              ) else {
            throw K65WatchfaceCompilerError.graphicsContextFailed
        }
        if Task.isCancelled { throw K65WatchfaceCompilerError.cancelled }

        let bin = try K65WatchfaceBinaryFormat.packBinary(
            faceID: verifiedID,
            name: config.name,
            previewImage: previewSmallRGBA,
            components: built.components
        )

        guard let parsed = XiaomiWearProtocol.parseWatchfaceBinary(bin, fallbackName: config.name),
              parsed.id == verifiedID else {
            throw K65WatchfaceCompilerError.selfVerificationFailed("XiaomiWearProtocol 头部回读不一致")
        }

        return K65CompiledWatchface(
            faceID: parsed.id,
            name: parsed.name,
            binaryData: bin,
            previewPNGData: previewPNG,
            componentCount: built.components.count,
            byteCount: bin.count
        )
    }

    // MARK: - Unified Single-Source-of-Truth Component Builder

    private static func buildWatchfaceComponents(
        config: K65WatchfaceConfig,
        normalizedPhotoData: Data?,
        previewOnly: Bool
    ) throws -> (components: [K65WatchfaceBinaryFormat.ComponentSpec], accent: UIColor) {
        let accent = colorFromHex(config.accentHex)
        let photoImage: UIImage?
        if config.theme == .customPhoto {
            if let data = normalizedPhotoData {
                guard let decoded = UIImage(data: data) else {
                    throw K65WatchfaceCompilerError.invalidPhotoData
                }
                photoImage = decoded
            } else {
                photoImage = nil
            }
        } else {
            photoImage = nil
        }

        let mCell = measureDigitCell(fontSize: 19, weight: .semibold, shadowBlur: 2.0)
        let pctCell = measureTextCell("%", fontSize: 17, weight: .semibold, shadowBlur: 2.0)
        let bottomBatX = computeBottomBatteryX(metricCell: mCell, percentCell: pctCell)

        let canvasSize = CGSize(width: K65WatchfaceBinaryFormat.canvasWidth, height: K65WatchfaceBinaryFormat.canvasHeight)
        guard let bgImage = renderBackgroundImage(config: config, accent: accent, customPhoto: photoImage, size: canvasSize, batteryLabelX: bottomBatX),
              let bgRGBA = extractStraightRGBA(from: bgImage, width: 320, height: 360) else {
            throw K65WatchfaceCompilerError.graphicsContextFailed
        }

        var components: [K65WatchfaceBinaryFormat.ComponentSpec] = [
            .init(x: 0, y: 0, staticImage: bgRGBA, dynamicFrames: [], widget: nil, previewSampleFrameIndices: [])
        ]

        // 预览模式仅渲染示例用到的帧号，极大降低滑块拖动时的计算耗时；编译模式渲染全部 0..9 / 0..6 完整帧
        switch config.layout {
        case .stackedHero:
            try appendStackedHeroComponents(to: &components, config: config, accent: accent, previewOnly: previewOnly)
        case .classicHorizontal:
            try appendClassicHorizontalComponents(to: &components, config: config, accent: accent, previewOnly: previewOnly)
        case .photoMinimalTop:
            try appendPhotoMinimalTopComponents(to: &components, config: config, accent: accent, previewOnly: previewOnly)
        }

        return (components, accent)
    }

    private static func appendStackedHeroComponents(
        to components: inout [K65WatchfaceBinaryFormat.ComponentSpec],
        config: K65WatchfaceConfig,
        accent: UIColor,
        previewOnly: Bool
    ) throws {
        // 按字体实际度量 + 阴影外扩安全边距分配字模尺寸（水平紧凑、底部预留 blur+offsetY，杜绝 0..9 与阴影裁切）
        let timeMetrics = measureDigitCell(fontSize: 70, weight: .bold, shadowBlur: 3.0)
        let hourDigits = try renderDigitSet(cell: timeMetrics, fontSize: 70, weight: .bold, color: .white, shadow: true, subset: previewOnly ? [1, 0] : nil)
        let minDigits  = try renderDigitSet(cell: timeMetrics, fontSize: 70, weight: .bold, color: accent, shadow: true, subset: previewOnly ? [0, 9] : nil)

        components.append(.init(
            x: 20, y: 32,
            staticImage: nil,
            dynamicFrames: hourDigits,
            widget: .init(category: .time, subtype: .normalOrHour, format: .decimal2Digit, coordinateType: .nss0),
            previewSampleFrameIndices: [1, 0]
        ))
        components.append(.init(
            x: 20, y: 32 + timeMetrics.height + 4,
            staticImage: nil,
            dynamicFrames: minDigits,
            widget: .init(category: .time, subtype: .minuteOrMonth, format: .decimal2Digit, coordinateType: .nss0),
            previewSampleFrameIndices: [0, 9]
        ))

        if config.showDateAndWeekday {
            let dateCell = measureDigitCell(fontSize: 20, weight: .semibold, shadowBlur: 2.0)
            let slashCell = measureTextCell("/", fontSize: 19, weight: .medium, shadowBlur: 0)
            let wkCell = measureWeekdayCell(fontSize: 19, weight: .semibold, shadowBlur: 2.0)

            let dateDigits = try renderDigitSet(cell: dateCell, fontSize: 20, weight: .semibold, color: UIColor(white: 0.90, alpha: 1), shadow: true, subset: previewOnly ? [0, 1, 2, 7] : nil)
            let slashImg = try renderTextGlyph("/", cell: slashCell, fontSize: 19, weight: .medium, color: UIColor(white: 0.68, alpha: 1), shadow: false)
            let weekdays = try renderWeekdaySet(cell: wkCell, fontSize: 19, color: accent, subset: previewOnly ? [1] : nil)

            let dateX = 186
            let slashX = dateX + dateCell.width * 2 + 2
            let dayX = slashX + slashCell.width + 2

            components.append(.init(
                x: dateX, y: 48,
                staticImage: nil,
                dynamicFrames: dateDigits,
                widget: .init(category: .day, subtype: .minuteOrMonth, format: .decimal2Digit, coordinateType: .nss0),
                previewSampleFrameIndices: [1, 2]
            ))
            components.append(.init(x: slashX, y: 48, staticImage: slashImg, dynamicFrames: [], widget: nil, previewSampleFrameIndices: []))
            components.append(.init(
                x: dayX, y: 48,
                staticImage: nil,
                dynamicFrames: dateDigits,
                widget: .init(category: .day, subtype: .secondOrDay, format: .decimal2Digit, coordinateType: .nss0),
                previewSampleFrameIndices: [0, 7]
            ))
            components.append(.init(
                x: dateX, y: 48 + dateCell.height + 6,
                staticImage: nil,
                dynamicFrames: weekdays,
                widget: .init(category: .day, subtype: .dayOfWeek, format: .image, coordinateType: .ss),
                previewSampleFrameIndices: [1]
            ))
        }

        try appendBottomMetricsRow(to: &components, config: config, accent: accent, rowY: 286, previewOnly: previewOnly)
    }

    private static func appendClassicHorizontalComponents(
        to components: inout [K65WatchfaceBinaryFormat.ComponentSpec],
        config: K65WatchfaceConfig,
        accent: UIColor,
        previewOnly: Bool
    ) throws {
        let timeCell = measureDigitCell(fontSize: 60, weight: .bold, shadowBlur: 3.0)
        let colonCell = measureTextCell(":", fontSize: 56, weight: .bold, shadowBlur: 3.0)
        let totalTimeW = timeCell.width * 4 + colonCell.width
        let startX = max(12, (K65WatchfaceBinaryFormat.canvasWidth - totalTimeW) / 2)

        let timeDigits = try renderDigitSet(cell: timeCell, fontSize: 60, weight: .bold, color: .white, shadow: true, subset: previewOnly ? [0, 1, 9] : nil)
        let colonImg = try renderTextGlyph(":", cell: colonCell, fontSize: 56, weight: .bold, color: accent, shadow: true)

        components.append(.init(
            x: startX, y: 112,
            staticImage: nil,
            dynamicFrames: timeDigits,
            widget: .init(category: .time, subtype: .normalOrHour, format: .decimal2Digit, coordinateType: .nss0),
            previewSampleFrameIndices: [1, 0]
        ))
        components.append(.init(
            x: startX + timeCell.width * 2, y: 110,
            staticImage: colonImg, dynamicFrames: [], widget: nil, previewSampleFrameIndices: []
        ))
        components.append(.init(
            x: startX + timeCell.width * 2 + colonCell.width, y: 112,
            staticImage: nil,
            dynamicFrames: timeDigits,
            widget: .init(category: .time, subtype: .minuteOrMonth, format: .decimal2Digit, coordinateType: .nss0),
            previewSampleFrameIndices: [0, 9]
        ))

        if config.showDateAndWeekday {
            let dateCell = measureDigitCell(fontSize: 19, weight: .semibold, shadowBlur: 2.0)
            let slashCell = measureTextCell("/", fontSize: 18, weight: .medium, shadowBlur: 0)
            let wkCell = measureWeekdayCell(fontSize: 18, weight: .semibold, shadowBlur: 2.0)
            let totalDateW = dateCell.width * 4 + slashCell.width + 12 + wkCell.width
            let dx = max(16, (K65WatchfaceBinaryFormat.canvasWidth - totalDateW) / 2)

            let dateDigits = try renderDigitSet(cell: dateCell, fontSize: 19, weight: .semibold, color: UIColor(white: 0.92, alpha: 1), shadow: true, subset: previewOnly ? [0, 1, 2, 7] : nil)
            let slashImg = try renderTextGlyph("/", cell: slashCell, fontSize: 18, weight: .medium, color: UIColor(white: 0.72, alpha: 1), shadow: false)
            let weekdays = try renderWeekdaySet(cell: wkCell, fontSize: 18, color: accent, subset: previewOnly ? [1] : nil)

            components.append(.init(
                x: dx, y: 74,
                staticImage: nil,
                dynamicFrames: dateDigits,
                widget: .init(category: .day, subtype: .minuteOrMonth, format: .decimal2Digit, coordinateType: .nss0),
                previewSampleFrameIndices: [1, 2]
            ))
            components.append(.init(x: dx + dateCell.width * 2, y: 74, staticImage: slashImg, dynamicFrames: [], widget: nil, previewSampleFrameIndices: []))
            components.append(.init(
                x: dx + dateCell.width * 2 + slashCell.width, y: 74,
                staticImage: nil,
                dynamicFrames: dateDigits,
                widget: .init(category: .day, subtype: .secondOrDay, format: .decimal2Digit, coordinateType: .nss0),
                previewSampleFrameIndices: [0, 7]
            ))
            components.append(.init(
                x: dx + dateCell.width * 4 + slashCell.width + 10, y: 74,
                staticImage: nil,
                dynamicFrames: weekdays,
                widget: .init(category: .day, subtype: .dayOfWeek, format: .image, coordinateType: .ss),
                previewSampleFrameIndices: [1]
            ))
        }

        try appendBottomMetricsRow(to: &components, config: config, accent: accent, rowY: 288, previewOnly: previewOnly)
    }

    private static func appendPhotoMinimalTopComponents(
        to components: inout [K65WatchfaceBinaryFormat.ComponentSpec],
        config: K65WatchfaceConfig,
        accent: UIColor,
        previewOnly: Bool
    ) throws {
        let timeCell = measureDigitCell(fontSize: 48, weight: .bold, shadowBlur: 2.5)
        let colonCell = measureTextCell(":", fontSize: 44, weight: .bold, shadowBlur: 2.5)
        let totalTimeW = timeCell.width * 4 + colonCell.width
        let startX = max(16, (K65WatchfaceBinaryFormat.canvasWidth - totalTimeW) / 2)

        let timeDigits = try renderDigitSet(cell: timeCell, fontSize: 48, weight: .bold, color: .white, shadow: true, subset: previewOnly ? [0, 1, 9] : nil)
        let colonImg = try renderTextGlyph(":", cell: colonCell, fontSize: 44, weight: .bold, color: accent, shadow: true)

        components.append(.init(
            x: startX, y: 22,
            staticImage: nil,
            dynamicFrames: timeDigits,
            widget: .init(category: .time, subtype: .normalOrHour, format: .decimal2Digit, coordinateType: .nss0),
            previewSampleFrameIndices: [1, 0]
        ))
        components.append(.init(x: startX + timeCell.width * 2, y: 20, staticImage: colonImg, dynamicFrames: [], widget: nil, previewSampleFrameIndices: []))
        components.append(.init(
            x: startX + timeCell.width * 2 + colonCell.width, y: 22,
            staticImage: nil,
            dynamicFrames: timeDigits,
            widget: .init(category: .time, subtype: .minuteOrMonth, format: .decimal2Digit, coordinateType: .nss0),
            previewSampleFrameIndices: [0, 9]
        ))

        if config.showDateAndWeekday {
            let dateCell = measureDigitCell(fontSize: 16, weight: .semibold, shadowBlur: 2.0)
            let slashCell = measureTextCell("/", fontSize: 15, weight: .medium, shadowBlur: 0)
            let wkCell = measureWeekdayCell(fontSize: 16, weight: .semibold, shadowBlur: 2.0)
            let totalDateW = dateCell.width * 4 + slashCell.width + 10 + wkCell.width
            let dx = max(16, (K65WatchfaceBinaryFormat.canvasWidth - totalDateW) / 2)
            let dy = 22 + timeCell.height + 2

            let dateDigits = try renderDigitSet(cell: dateCell, fontSize: 16, weight: .semibold, color: UIColor(white: 0.94, alpha: 1), shadow: true, subset: previewOnly ? [0, 1, 2, 7] : nil)
            let slashImg = try renderTextGlyph("/", cell: slashCell, fontSize: 15, weight: .medium, color: UIColor(white: 0.78, alpha: 1), shadow: false)
            let weekdays = try renderWeekdaySet(cell: wkCell, fontSize: 16, color: accent, subset: previewOnly ? [1] : nil)

            components.append(.init(
                x: dx, y: dy,
                staticImage: nil,
                dynamicFrames: dateDigits,
                widget: .init(category: .day, subtype: .minuteOrMonth, format: .decimal2Digit, coordinateType: .nss0),
                previewSampleFrameIndices: [1, 2]
            ))
            components.append(.init(x: dx + dateCell.width * 2, y: dy, staticImage: slashImg, dynamicFrames: [], widget: nil, previewSampleFrameIndices: []))
            components.append(.init(
                x: dx + dateCell.width * 2 + slashCell.width, y: dy,
                staticImage: nil,
                dynamicFrames: dateDigits,
                widget: .init(category: .day, subtype: .secondOrDay, format: .decimal2Digit, coordinateType: .nss0),
                previewSampleFrameIndices: [0, 7]
            ))
            components.append(.init(
                x: dx + dateCell.width * 4 + slashCell.width + 8, y: dy,
                staticImage: nil,
                dynamicFrames: weekdays,
                widget: .init(category: .day, subtype: .dayOfWeek, format: .image, coordinateType: .ss),
                previewSampleFrameIndices: [1]
            ))
        }

        if config.showBattery {
            let batCell = measureDigitCell(fontSize: 16, weight: .semibold, shadowBlur: 2.0)
            let pctCell = measureTextCell("%", fontSize: 15, weight: .medium, shadowBlur: 2.0)
            let batDigits = try renderDigitSet(cell: batCell, fontSize: 16, weight: .semibold, color: UIColor(white: 0.94, alpha: 1), shadow: true, subset: previewOnly ? [9, 2] : nil)
            let pctImg = try renderTextGlyph("%", cell: pctCell, fontSize: 15, weight: .medium, color: accent, shadow: true)
            let bx = K65WatchfaceBinaryFormat.canvasWidth - (batCell.width * 3 + pctCell.width) - 18
            let by = K65WatchfaceBinaryFormat.canvasHeight - max(batCell.height, pctCell.height) - 14
            components.append(.init(
                x: bx, y: by,
                staticImage: pctImg,
                dynamicFrames: batDigits,
                widget: .init(category: .battery, subtype: .normalOrHour, format: .decimal3Digit, coordinateType: .nss),
                previewSampleFrameIndices: [9, 2]
            ))
        }
    }

    private static func computeBottomBatteryX(metricCell: GlyphCell, percentCell: GlyphCell) -> Int {
        min(224, K65WatchfaceBinaryFormat.canvasWidth - (metricCell.width * 3 + percentCell.width) - 16)
    }

    private static func appendBottomMetricsRow(
        to components: inout [K65WatchfaceBinaryFormat.ComponentSpec],
        config: K65WatchfaceConfig,
        accent: UIColor,
        rowY: Int,
        previewOnly: Bool
    ) throws {
        let mCell = measureDigitCell(fontSize: 19, weight: .semibold, shadowBlur: 2.0)
        let pctCell = measureTextCell("%", fontSize: 17, weight: .semibold, shadowBlur: 2.0)

        if config.showSteps {
            let stepDigits = try renderDigitSet(cell: mCell, fontSize: 19, weight: .semibold, color: .white, shadow: true, subset: previewOnly ? [8, 4, 2, 0] : nil)
            components.append(.init(
                x: 22, y: rowY,
                staticImage: nil,
                dynamicFrames: stepDigits,
                widget: .init(category: .steps, subtype: .normalOrHour, format: .decimal5Digit, coordinateType: .nss),
                previewSampleFrameIndices: [8, 4, 2, 0]
            ))
        }

        if config.showHeartRate {
            let hrDigits = try renderDigitSet(cell: mCell, fontSize: 19, weight: .semibold, color: UIColor(red: 1.0, green: 0.45, blue: 0.52, alpha: 1), shadow: true, subset: previewOnly ? [7, 2] : nil)
            components.append(.init(
                x: 138, y: rowY,
                staticImage: nil,
                dynamicFrames: hrDigits,
                widget: .init(category: .heartRate, subtype: .normalOrHour, format: .decimal3Digit, coordinateType: .nss),
                previewSampleFrameIndices: [7, 2]
            ))
        }

        if config.showBattery {
            let batDigits = try renderDigitSet(cell: mCell, fontSize: 19, weight: .semibold, color: .white, shadow: true, subset: previewOnly ? [9, 2] : nil)
            let pctImg = try renderTextGlyph("%", cell: pctCell, fontSize: 17, weight: .semibold, color: accent, shadow: true)
            let batX = computeBottomBatteryX(metricCell: mCell, percentCell: pctCell)
            components.append(.init(
                x: batX, y: rowY,
                staticImage: pctImg,
                dynamicFrames: batDigits,
                widget: .init(category: .battery, subtype: .normalOrHour, format: .decimal3Digit, coordinateType: .nss),
                previewSampleFrameIndices: [9, 2]
            ))
        }
    }

    // MARK: - Single-Source RGB565-Quantized Preview Compositor (Same Frames + Same Coordinates)

    /// 模拟 K65 `0x07` 图像编码的 RGB565 量化与还原（与 `encodeImagePropertyBlock` 使用同一公式）
    @inline(__always)
    private static func quantizeRGB565Channel(_ r: UInt8, _ g: UInt8, _ b: UInt8) -> (UInt8, UInt8, UInt8) {
        let r5 = (Int(r) * 31 + 127) / 255
        let g6 = (Int(g) * 63 + 127) / 255
        let b5 = (Int(b) * 31 + 127) / 255
        let qr = UInt8((r5 * 255 + 15) / 31)
        let qg = UInt8((g6 * 255 + 31) / 63)
        let qb = UInt8((b5 * 255 + 15) / 31)
        return (qr, qg, qb)
    }

    private static func compositePreviewRGBA(components: [K65WatchfaceBinaryFormat.ComponentSpec]) -> K65WatchfaceBinaryFormat.RawRGBAImage? {
        guard let bg = components.first?.staticImage,
              bg.width == K65WatchfaceBinaryFormat.canvasWidth,
              bg.height == K65WatchfaceBinaryFormat.canvasHeight else {
            return nil
        }
        let cw = bg.width
        let ch = bg.height
        var canvas = bg.rgba
        let bgPixels = cw * ch
        for p in 0..<bgPixels {
            let idx = p * 4
            let (qr, qg, qb) = quantizeRGB565Channel(canvas[idx], canvas[idx + 1], canvas[idx + 2])
            canvas[idx]     = qr
            canvas[idx + 1] = qg
            canvas[idx + 2] = qb
            canvas[idx + 3] = 255
        }

        func blendOver(src: K65WatchfaceBinaryFormat.RawRGBAImage, atX ox: Int, atY oy: Int) {
            let sw = src.width
            let sh = src.height
            let sbytes = src.rgba
            for sy in 0..<sh {
                let dy = oy + sy
                guard dy >= 0 && dy < ch else { continue }
                for sx in 0..<sw {
                    let dx = ox + sx
                    guard dx >= 0 && dx < cw else { continue }
                    let sIdx = (sy * sw + sx) * 4
                    let sa = Int(sbytes[sIdx + 3])
                    if sa == 0 { continue }
                    let (sr, sg, sb) = quantizeRGB565Channel(sbytes[sIdx], sbytes[sIdx + 1], sbytes[sIdx + 2])
                    let dIdx = (dy * cw + dx) * 4
                    if sa == 255 {
                        canvas[dIdx]     = sr
                        canvas[dIdx + 1] = sg
                        canvas[dIdx + 2] = sb
                        canvas[dIdx + 3] = 255
                    } else {
                        let invA = 255 - sa
                        canvas[dIdx]     = UInt8((Int(sr) * sa + Int(canvas[dIdx]) * invA + 127) / 255)
                        canvas[dIdx + 1] = UInt8((Int(sg) * sa + Int(canvas[dIdx + 1]) * invA + 127) / 255)
                        canvas[dIdx + 2] = UInt8((Int(sb) * sa + Int(canvas[dIdx + 2]) * invA + 127) / 255)
                        canvas[dIdx + 3] = 255
                    }
                }
            }
        }

        for comp in components.dropFirst() {
            if !comp.dynamicFrames.isEmpty {
                var curX = comp.x
                for frameIdx in comp.previewSampleFrameIndices {
                    guard frameIdx >= 0 && frameIdx < comp.dynamicFrames.count else { continue }
                    let frame = comp.dynamicFrames[frameIdx]
                    blendOver(src: frame, atX: curX, atY: comp.y)
                    curX += frame.width
                }
                // 静态后缀图（例如电池 `%`）紧随动态数字之后绘制
                if let suffix = comp.staticImage {
                    blendOver(src: suffix, atX: curX, atY: comp.y)
                }
            } else if let st = comp.staticImage {
                blendOver(src: st, atX: comp.x, atY: comp.y)
            }
        }

        return K65WatchfaceBinaryFormat.RawRGBAImage(width: cw, height: ch, rgba: canvas)
    }

    private static func makeUIImage(fromStraightRGBA img: K65WatchfaceBinaryFormat.RawRGBAImage) -> UIImage? {
        let w = img.width
        let h = img.height
        let bytesPerRow = w * 4
        var premul = img.rgba
        let pxCount = w * h
        for p in 0..<pxCount {
            let idx = p * 4
            let a = Int(premul[idx + 3])
            if a < 255 {
                premul[idx]     = UInt8((Int(premul[idx]) * a + 127) / 255)
                premul[idx + 1] = UInt8((Int(premul[idx + 1]) * a + 127) / 255)
                premul[idx + 2] = UInt8((Int(premul[idx + 2]) * a + 127) / 255)
            }
        }
        let data = Data(premul)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
        guard let cg = CGImage(
            width: w,
            height: h,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: bytesPerRow,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        ) else { return nil }
        return UIImage(cgImage: cg)
    }

    // MARK: - Font-Metric-Driven Glyph Measurement & Safe Rasterization

    private struct GlyphCell {
        let width: Int
        let height: Int
        let padX: Int
        let padTop: Int
        let padBottom: Int
        let shadowBlur: CGFloat
        let useMonospacedDigits: Bool
    }

    private static func makeFont(size: CGFloat, weight: UIFont.Weight, monospacedDigits: Bool) -> UIFont {
        monospacedDigits
            ? UIFont.monospacedDigitSystemFont(ofSize: size, weight: weight)
            : UIFont.systemFont(ofSize: size, weight: weight)
    }

    private static func measureDigitCell(fontSize: CGFloat, weight: UIFont.Weight, shadowBlur: CGFloat) -> GlyphCell {
        let font = makeFont(size: fontSize, weight: weight, monospacedDigits: true)
        let attrs: [NSAttributedString.Key: Any] = [.font: font]
        var maxW: CGFloat = 0
        var maxH: CGFloat = ceil(font.lineHeight)
        for d in 0...9 {
            let sz = NSString(string: "\(d)").size(withAttributes: attrs)
            maxW = max(maxW, ceil(sz.width))
            maxH = max(maxH, ceil(sz.height))
        }
        let padX = shadowBlur > 0 ? Int(ceil(shadowBlur)) : 1
        let padTop = shadowBlur > 0 ? Int(ceil(shadowBlur)) : 1
        let padBottom = shadowBlur > 0 ? Int(ceil(shadowBlur + 2.0)) : 1
        return GlyphCell(
            width: Int(maxW) + padX * 2,
            height: Int(maxH) + padTop + padBottom,
            padX: padX,
            padTop: padTop,
            padBottom: padBottom,
            shadowBlur: shadowBlur,
            useMonospacedDigits: true
        )
    }

    private static func measureWeekdayCell(fontSize: CGFloat, weight: UIFont.Weight, shadowBlur: CGFloat) -> GlyphCell {
        let font = makeFont(size: fontSize, weight: weight, monospacedDigits: false)
        let attrs: [NSAttributedString.Key: Any] = [.font: font]
        let labels = ["周日", "周一", "周二", "周三", "周四", "周五", "周六"]
        var maxW: CGFloat = 0
        var maxH: CGFloat = ceil(font.lineHeight)
        for label in labels {
            let sz = NSString(string: label).size(withAttributes: attrs)
            maxW = max(maxW, ceil(sz.width))
            maxH = max(maxH, ceil(sz.height))
        }
        let padX = shadowBlur > 0 ? Int(ceil(shadowBlur)) : 1
        let padTop = shadowBlur > 0 ? Int(ceil(shadowBlur)) : 1
        let padBottom = shadowBlur > 0 ? Int(ceil(shadowBlur + 2.0)) : 1
        return GlyphCell(
            width: Int(maxW) + padX * 2,
            height: Int(maxH) + padTop + padBottom,
            padX: padX,
            padTop: padTop,
            padBottom: padBottom,
            shadowBlur: shadowBlur,
            useMonospacedDigits: false
        )
    }

    private static func measureTextCell(_ text: String, fontSize: CGFloat, weight: UIFont.Weight, shadowBlur: CGFloat) -> GlyphCell {
        let font = makeFont(size: fontSize, weight: weight, monospacedDigits: true)
        let sz = NSString(string: text).size(withAttributes: [.font: font])
        let padX = shadowBlur > 0 ? Int(ceil(shadowBlur)) : 1
        let padTop = shadowBlur > 0 ? Int(ceil(shadowBlur)) : 1
        let padBottom = shadowBlur > 0 ? Int(ceil(shadowBlur + 2.0)) : 1
        return GlyphCell(
            width: Int(ceil(sz.width)) + padX * 2,
            height: Int(ceil(max(sz.height, font.lineHeight))) + padTop + padBottom,
            padX: padX,
            padTop: padTop,
            padBottom: padBottom,
            shadowBlur: shadowBlur,
            useMonospacedDigits: true
        )
    }

    private static func renderBackgroundImage(
        config: K65WatchfaceConfig,
        accent: UIColor,
        customPhoto: UIImage?,
        size: CGSize,
        batteryLabelX: Int
    ) -> UIImage? {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: size, format: format)

        return renderer.image { ctx in
            let cg = ctx.cgContext
            let rect = CGRect(origin: .zero, size: size)

            UIColor.black.setFill()
            cg.fill(rect)

            if config.theme == .customPhoto, let photo = customPhoto {
                drawAspectFill(photo, in: rect, context: cg)
                let dimAlpha = CGFloat(max(0.05, min(0.75, config.photoDimming)))
                let colors = [
                    UIColor.black.withAlphaComponent(min(0.82, dimAlpha + 0.25)).cgColor,
                    UIColor.black.withAlphaComponent(dimAlpha * 0.45).cgColor,
                    UIColor.black.withAlphaComponent(min(0.85, dimAlpha + 0.30)).cgColor
                ] as CFArray
                if let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0.0, 0.52, 1.0]) {
                    cg.drawLinearGradient(grad, start: CGPoint(x: 0, y: 0), end: CGPoint(x: 0, y: size.height), options: [])
                }
            } else {
                drawThemeBackdrop(theme: config.theme, accent: accent, in: rect, context: cg)
            }

            if config.layout != .photoMinimalTop {
                let labelY: CGFloat = (config.layout == .stackedHero) ? 264 : 266
                UIColor(white: 1.0, alpha: 0.14).setFill()
                cg.fill(CGRect(x: 22, y: labelY - 12, width: size.width - 44, height: 1))

                let labelAttrs: [NSAttributedString.Key: Any] = [
                    .font: UIFont.systemFont(ofSize: 13, weight: .semibold),
                    .foregroundColor: UIColor(white: 0.62, alpha: 1)
                ]
                if config.showSteps {
                    NSString(string: "步数").draw(at: CGPoint(x: 22, y: labelY), withAttributes: labelAttrs)
                }
                if config.showHeartRate {
                    let hrAttrs: [NSAttributedString.Key: Any] = [
                        .font: UIFont.systemFont(ofSize: 13, weight: .semibold),
                        .foregroundColor: UIColor(red: 1.0, green: 0.48, blue: 0.54, alpha: 0.92)
                    ]
                    NSString(string: "心率").draw(at: CGPoint(x: 138, y: labelY), withAttributes: hrAttrs)
                }
                if config.showBattery {
                    NSString(string: "电量").draw(at: CGPoint(x: CGFloat(batteryLabelX), y: labelY), withAttributes: labelAttrs)
                }
            }
        }
    }

    private static func drawThemeBackdrop(theme: K65WatchfaceTheme, accent: UIColor, in rect: CGRect, context cg: CGContext) {
        let cs = CGColorSpaceCreateDeviceRGB()
        switch theme {
        case .glacierFrost:
            let colors = [
                accent.withAlphaComponent(0.28).cgColor,
                UIColor(red: 0.04, green: 0.09, blue: 0.16, alpha: 1).cgColor,
                UIColor.black.cgColor
            ] as CFArray
            if let radial = CGGradient(colorsSpace: cs, colors: colors, locations: [0.0, 0.45, 1.0]) {
                cg.drawRadialGradient(
                    radial,
                    startCenter: CGPoint(x: rect.width * 0.78, y: rect.height * 0.22),
                    startRadius: 8,
                    endCenter: CGPoint(x: rect.width * 0.78, y: rect.height * 0.22),
                    endRadius: 240,
                    options: [.drawsAfterEndLocation]
                )
            }
            cg.setStrokeColor(accent.withAlphaComponent(0.22).cgColor)
            cg.setLineWidth(1.5)
            cg.strokeEllipse(in: CGRect(x: 186, y: 126, width: 108, height: 108))
            cg.setStrokeColor(UIColor.white.withAlphaComponent(0.10).cgColor)
            cg.setLineWidth(1)
            cg.strokeEllipse(in: CGRect(x: 202, y: 142, width: 76, height: 76))

        case .obsidianTelemetry:
            let borderRect = rect.insetBy(dx: 8, dy: 8)
            let path = UIBezierPath(roundedRect: borderRect, cornerRadius: 36)
            UIColor(white: 1.0, alpha: 0.08).setStroke()
            path.lineWidth = 1.5
            path.stroke()

            let tagAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.monospacedSystemFont(ofSize: 11, weight: .bold),
                .foregroundColor: accent.withAlphaComponent(0.75)
            ]
            NSString(string: "GLACIER · K65").draw(at: CGPoint(x: 186, y: 194), withAttributes: tagAttrs)

        case .auroraPolar:
            let colors = [
                UIColor(red: 0.03, green: 0.22, blue: 0.20, alpha: 1).cgColor,
                UIColor(red: 0.02, green: 0.09, blue: 0.14, alpha: 1).cgColor,
                UIColor.black.cgColor
            ] as CFArray
            if let grad = CGGradient(colorsSpace: cs, colors: colors, locations: [0.0, 0.48, 1.0]) {
                cg.drawLinearGradient(grad, start: CGPoint(x: 0, y: 0), end: CGPoint(x: rect.width, y: rect.height), options: [])
            }

        case .alpineAmber:
            let colors = [
                UIColor(red: 0.22, green: 0.11, blue: 0.02, alpha: 1).cgColor,
                UIColor(red: 0.07, green: 0.05, blue: 0.04, alpha: 1).cgColor,
                UIColor.black.cgColor
            ] as CFArray
            if let grad = CGGradient(colorsSpace: cs, colors: colors, locations: [0.0, 0.46, 1.0]) {
                cg.drawLinearGradient(grad, start: CGPoint(x: rect.width, y: 0), end: CGPoint(x: 0, y: rect.height), options: [])
            }

        case .customPhoto:
            break
        }
    }

    private static func renderDigitSet(
        cell: GlyphCell,
        fontSize: CGFloat,
        weight: UIFont.Weight,
        color: UIColor,
        shadow: Bool = false,
        subset: Set<Int>? = nil
    ) throws -> [K65WatchfaceBinaryFormat.RawRGBAImage] {
        let transparentPlaceholder = K65WatchfaceBinaryFormat.RawRGBAImage(
            width: cell.width,
            height: cell.height,
            rgba: [UInt8](repeating: 0, count: cell.width * cell.height * 4)
        )
        var frames: [K65WatchfaceBinaryFormat.RawRGBAImage] = []
        frames.reserveCapacity(10)
        for d in 0...9 {
            if Task.isCancelled { throw K65WatchfaceCompilerError.cancelled }
            if let subset, !subset.contains(d) {
                frames.append(transparentPlaceholder)
                continue
            }
            let glyph = try renderTextGlyph(
                "\(d)",
                cell: cell,
                fontSize: fontSize,
                weight: weight,
                color: color,
                shadow: shadow
            )
            frames.append(glyph)
        }
        return frames
    }

    /// 严格对齐 K65 固件实测星期索引：0=周日, 1=周一, 2=周二, 3=周三, 4=周四, 5=周五, 6=周六
    private static func renderWeekdaySet(
        cell: GlyphCell,
        fontSize: CGFloat,
        color: UIColor,
        subset: Set<Int>? = nil
    ) throws -> [K65WatchfaceBinaryFormat.RawRGBAImage] {
        let labels = ["周日", "周一", "周二", "周三", "周四", "周五", "周六"]
        let transparentPlaceholder = K65WatchfaceBinaryFormat.RawRGBAImage(
            width: cell.width,
            height: cell.height,
            rgba: [UInt8](repeating: 0, count: cell.width * cell.height * 4)
        )
        var frames: [K65WatchfaceBinaryFormat.RawRGBAImage] = []
        frames.reserveCapacity(7)
        for (idx, label) in labels.enumerated() {
            if Task.isCancelled { throw K65WatchfaceCompilerError.cancelled }
            if let subset, !subset.contains(idx) {
                frames.append(transparentPlaceholder)
                continue
            }
            let glyph = try renderTextGlyph(
                label,
                cell: cell,
                fontSize: fontSize,
                weight: .semibold,
                color: color,
                shadow: true
            )
            frames.append(glyph)
        }
        return frames
    }

    private static func renderTextGlyph(
        _ text: String,
        cell: GlyphCell,
        fontSize: CGFloat,
        weight: UIFont.Weight,
        color: UIColor,
        shadow: Bool = false
    ) throws -> K65WatchfaceBinaryFormat.RawRGBAImage {
        let size = CGSize(width: cell.width, height: cell.height)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: size, format: format)

        let img = renderer.image { _ in
            let font = makeFont(size: fontSize, weight: weight, monospacedDigits: cell.useMonospacedDigits)
            let para = NSMutableParagraphStyle()
            para.alignment = .center
            var attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: color,
                .paragraphStyle: para
            ]
            if shadow && cell.shadowBlur > 0 {
                let sh = NSShadow()
                sh.shadowColor = UIColor.black.withAlphaComponent(0.50)
                sh.shadowBlurRadius = cell.shadowBlur
                sh.shadowOffset = CGSize(width: 0, height: 1.5)
                attrs[.shadow] = sh
            }
            let ns = NSString(string: text)
            let measured = ns.size(withAttributes: [.font: font])
            let availH = max(0, size.height - CGFloat(cell.padTop + cell.padBottom))
            let drawY = CGFloat(cell.padTop) + max(0, (availH - measured.height) / 2.0)
            ns.draw(in: CGRect(x: 0, y: drawY, width: size.width, height: measured.height), withAttributes: attrs)
        }

        guard let rgba = extractStraightRGBA(from: img, width: cell.width, height: cell.height) else {
            throw K65WatchfaceCompilerError.graphicsContextFailed
        }
        return rgba
    }

    /// P1-1 修复：在 `buffer.withUnsafeMutableBytes` 闭包内创建、绘制并结束 `CGContext` 生命周期，
    /// 彻底消除隐式数组指针逃逸；闭包退出后再做反预乘还原 straight RGBA！
    private static func extractStraightRGBA(from image: UIImage, width: Int, height: Int) -> K65WatchfaceBinaryFormat.RawRGBAImage? {
        guard let cgImage = image.cgImage, width > 0, height > 0 else { return nil }
        let bytesPerRow = width * 4
        var buffer = [UInt8](repeating: 0, count: height * bytesPerRow)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

        let drewOK: Bool = buffer.withUnsafeMutableBytes { rawBuf in
            guard let baseAddress = rawBuf.baseAddress,
                  let ctx = CGContext(
                    data: baseAddress,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: bytesPerRow,
                    space: colorSpace,
                    bitmapInfo: bitmapInfo
                  ) else {
                return false
            }
            ctx.clear(CGRect(x: 0, y: 0, width: width, height: height))
            ctx.interpolationQuality = .high
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drewOK else { return nil }

        let totalPixels = width * height
        for p in 0..<totalPixels {
            let idx = p * 4
            let a = Int(buffer[idx + 3])
            if a > 0 && a < 255 {
                buffer[idx]     = UInt8(min(255, (Int(buffer[idx]) * 255 + a / 2) / a))
                buffer[idx + 1] = UInt8(min(255, (Int(buffer[idx + 1]) * 255 + a / 2) / a))
                buffer[idx + 2] = UInt8(min(255, (Int(buffer[idx + 2]) * 255 + a / 2) / a))
            }
        }
        return K65WatchfaceBinaryFormat.RawRGBAImage(width: width, height: height, rgba: buffer)
    }

    private static func drawAspectFill(_ image: UIImage, in targetRect: CGRect, context: CGContext) {
        let imgSize = image.size
        guard imgSize.width > 0 && imgSize.height > 0 else { return }
        let scale = max(targetRect.width / imgSize.width, targetRect.height / imgSize.height)
        let drawW = imgSize.width * scale
        let drawH = imgSize.height * scale
        let drawRect = CGRect(
            x: targetRect.midX - drawW / 2.0,
            y: targetRect.midY - drawH / 2.0,
            width: drawW,
            height: drawH
        )
        context.saveGState()
        context.clip(to: targetRect)
        image.draw(in: drawRect)
        context.restoreGState()
    }

    private static func resizeImage(_ image: UIImage, to size: CGSize) -> UIImage? {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
    }

    static func colorFromHex(_ hex: String) -> UIColor {
        let cleaned = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        guard cleaned.count == 6, let val = UInt32(cleaned, radix: 16) else {
            return UIColor(red: 0.22, green: 0.74, blue: 0.97, alpha: 1)
        }
        return UIColor(
            red: CGFloat((val >> 16) & 0xFF) / 255.0,
            green: CGFloat((val >> 8) & 0xFF) / 255.0,
            blue: CGFloat(val & 0xFF) / 255.0,
            alpha: 1.0
        )
    }
}
