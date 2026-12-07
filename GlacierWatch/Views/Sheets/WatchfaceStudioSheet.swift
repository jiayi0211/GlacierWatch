import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

/// 支持通过系统文件选择器导出合法 Redmi Watch 2 `.bin` 表盘包
struct K65WatchfaceBinaryDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.data] }
    var data: Data

    init(data: Data = Data()) {
        self.data = data
    }

    init(configuration: ReadConfiguration) throws {
        self.data = configuration.file.regularFileContents ?? Data()
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

/// 冰川自定义表盘工坊（阶段 2）：
/// 在 iPhone 本机直接渲染并编译 Redmi Watch 2 (`midr.watch.k65`, 320×360) 合法 `5A A5 34 12` `.bin` 表盘包，
/// 同源字模与坐标 RGB565 量化预览，相册写真经 ImageIO 自动降采样 + EXIF 校正，所有异步任务带请求代次防乱序覆盖。
struct WatchfaceStudioSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @EnvironmentObject private var app: AppState

    @State private var config = K65WatchfaceConfig()
    @State private var selectedPhotoItem: PhotosPickerItem? = nil
    @State private var normalizedPhotoData: Data? = nil
    @State private var isLoadingPhoto: Bool = false
    @State private var photoLoadError: String? = nil

    @State private var previewImage: UIImage? = nil
    @State private var isCompiling: Bool = false
    @State private var compileError: String? = nil
    @State private var lastCompiled: K65CompiledWatchface? = nil
    @State private var showBinaryExporter: Bool = false

    // 统一任务句柄与单调请求序号（彻底消除乱序覆盖与关闭后幽灵安装）
    @State private var photoLoadTask: Task<Void, Never>? = nil
    @State private var photoRequestToken: UInt64 = 0
    @State private var previewRenderTask: Task<Void, Never>? = nil
    @State private var previewRequestToken: UInt64 = 0
    @State private var compileTask: Task<Void, Never>? = nil
    @State private var compileRequestToken: UInt64 = 0

    var body: some View {
        NavigationView {
            ScrollView(showsIndicators: false) {
                VStack(spacing: 16) {
                    watchBezelPreviewStage
                    themeAndPhotoCard
                    layoutAndAccentCard
                    widgetsAndIdentityCard
                    actionFooterCard
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
            .background(GlacierTheme.pageBackground(scheme).ignoresSafeArea())
            .navigationTitle("冰川表盘工坊")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") {
                        cancelAllTasksAndResetBusyState()
                        dismiss()
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        regenerateRandomFaceID()
                    } label: {
                        Label("换新 ID", systemImage: "dice")
                            .font(.system(size: 13, weight: .semibold))
                    }
                    .disabled(isCompiling)
                    .accessibilityLabel("生成新的表盘数字 ID")
                }
            }
        }
        .interactiveDismissDisabled(isCompiling)
        .onAppear {
            schedulePreviewRender()
        }
        .onDisappear {
            cancelAllTasksAndResetBusyState()
        }
        .onChange(of: config) { _ in
            schedulePreviewRender()
        }
        .onChange(of: selectedPhotoItem) { newItem in
            handlePhotoSelectionChanged(newItem)
        }
        .fileExporter(
            isPresented: $showBinaryExporter,
            document: K65WatchfaceBinaryDocument(data: lastCompiled?.binaryData ?? Data()),
            contentType: .data,
            defaultFilename: "GlacierK65_\(lastCompiled?.faceID ?? config.faceID).bin"
        ) { result in
            switch result {
            case .success:
                app.showToast("已导出 Redmi Watch 2 表盘 .bin 文件", icon: "checkmark.circle.fill")
            case .failure(let err):
                compileError = "导出失败：\(err.localizedDescription)"
            }
        }
    }

    // MARK: - 1. Hardware-Proportioned Redmi Watch 2 AMOLED Preview

    private var watchBezelPreviewStage: some View {
        VStack(spacing: 10) {
            ZStack(alignment: .trailing) {
                RoundedRectangle(cornerRadius: 3, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [Color(white: 0.42), Color(white: 0.22), Color(white: 0.36)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .frame(width: 6, height: 34)
                    .offset(x: 4, y: -18)

                ZStack {
                    RoundedRectangle(cornerRadius: 38, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [Color(white: 0.20), Color(white: 0.08)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 38, style: .continuous)
                                .stroke(Color.white.opacity(0.18), lineWidth: 1.2)
                        )
                        .frame(width: 204, height: 228)
                        .shadow(color: Color.black.opacity(0.32), radius: 18, x: 0, y: 10)

                    Group {
                        if let uiImg = previewImage {
                            Image(uiImage: uiImg)
                                .resizable()
                                .interpolation(.high)
                                .aspectRatio(contentMode: .fill)
                        } else {
                            Color.black
                                .overlay(ProgressView().tint(.white))
                        }
                    }
                    .frame(width: 184, height: 207)
                    .clipShape(RoundedRectangle(cornerRadius: 30, style: .continuous))
                }
            }
            .padding(.top, 4)

            HStack(spacing: 8) {
                Label("320×360 同源字模", systemImage: "applewatch")
                Text("·")
                Text("5A A5 34 12")
                if let compiled = lastCompiled {
                    Text("·")
                    Text("\(compiled.formattedSizeText) · \(compiled.componentCount) 组件")
                        .foregroundColor(GlacierTheme.accentBlue)
                }
            }
            .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
            .foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 14)
        .glacierCard()
    }

    // MARK: - 2. Theme & Photo Picker

    private var themeAndPhotoCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("主题风格")
                .font(.subheadline.weight(.bold))

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(K65WatchfaceTheme.allCases) { theme in
                        let isSelected = (config.theme == theme)
                        Button {
                            config.theme = theme
                            config.accentHex = theme.defaultAccentHex
                            if theme == .customPhoto && config.layout == .stackedHero {
                                config.layout = .photoMinimalTop
                            }
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(theme.rawValue)
                                    .font(.system(size: 13, weight: .semibold))
                                Text(theme.subtitle)
                                    .font(.system(size: 10.5))
                                    .lineLimit(1)
                                    .opacity(isSelected ? 0.88 : 0.65)
                            }
                            .foregroundColor(isSelected ? .white : .primary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 9)
                            .frame(minHeight: 44)
                            .background(
                                RoundedRectangle(cornerRadius: 13, style: .continuous)
                                    .fill(isSelected ? GlacierTheme.accentBlue : Color.secondary.opacity(0.10))
                            )
                        }
                        .buttonStyle(.plain)
                        .disabled(isCompiling)
                        .accessibilityLabel("\(theme.rawValue)，\(theme.subtitle)")
                    }
                }
            }

            if config.theme == .customPhoto {
                VStack(alignment: .leading, spacing: 10) {
                    PhotosPicker(selection: $selectedPhotoItem, matching: .images, photoLibrary: .shared()) {
                        HStack {
                            if isLoadingPhoto {
                                ProgressView()
                                    .scaleEffect(0.85)
                            } else {
                                Image(systemName: "photo.on.rectangle.angled")
                                    .font(.system(size: 15, weight: .semibold))
                            }
                            Text(isLoadingPhoto ? "正在降采样处理照片…" : (normalizedPhotoData == nil ? "从相册选择背景照片…" : "更换相册照片（已优化载入）"))
                                .font(.system(size: 14, weight: .semibold))
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundColor(.secondary)
                        }
                        .foregroundColor(GlacierTheme.deepBlue)
                        .padding(.horizontal, 13)
                        .frame(minHeight: 44)
                        .background(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(GlacierTheme.accentBlue.opacity(0.12))
                        )
                    }
                    .disabled(isCompiling)

                    if let photoErr = photoLoadError {
                        Label(photoErr, systemImage: "exclamationmark.triangle.fill")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(.red)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("照片护眼暗角压暗")
                                .font(.system(size: 12.5, weight: .medium))
                            Spacer()
                            Text("\(Int((config.photoDimming * 100).rounded()))%")
                                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                .foregroundColor(.secondary)
                        }
                        Slider(value: $config.photoDimming, in: 0.08...0.65, step: 0.02)
                            .tint(GlacierTheme.accentBlue)
                            .disabled(isCompiling)
                    }
                }
                .padding(.top, 2)
            }
        }
        .glacierCard()
    }

    // MARK: - 3. Layout & Accent Color

    private var layoutAndAccentCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 8) {
                Text("时间排版")
                    .font(.subheadline.weight(.bold))

                Picker("时间排版", selection: $config.layout) {
                    ForEach(K65WatchfaceLayout.allCases) { layout in
                        Text(layout.rawValue).tag(layout)
                    }
                }
                .pickerStyle(.segmented)
                .disabled(isCompiling)
            }

            Divider().opacity(0.45)

            VStack(alignment: .leading, spacing: 8) {
                Text("强调色")
                    .font(.subheadline.weight(.bold))

                HStack(spacing: 10) {
                    ForEach(K65WatchfaceAccentPreset.presets) { preset in
                        let isSelected = (config.accentHex.uppercased() == preset.hex.uppercased())
                        let swatchColor = Color(K65WatchfaceCompiler.colorFromHex(preset.hex))
                        Button {
                            config.accentHex = preset.hex
                        } label: {
                            ZStack {
                                Circle()
                                    .fill(swatchColor)
                                    .frame(width: 30, height: 30)
                                    .overlay(
                                        Circle()
                                            .stroke(Color.primary.opacity(isSelected ? 0.85 : 0.16), lineWidth: isSelected ? 2.5 : 1)
                                            .padding(-3)
                                    )
                                if isSelected {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 12, weight: .bold))
                                        .foregroundColor(preset.id == "snow" ? .black : .white)
                                }
                            }
                            .frame(width: 44, height: 44)
                        }
                        .buttonStyle(.plain)
                        .disabled(isCompiling)
                        .accessibilityLabel(preset.name)
                    }
                }
            }
        }
        .glacierCard()
    }

    // MARK: - 4. Dynamic Widgets & Identity

    private var widgetsAndIdentityCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("表端实时动态组件")
                .font(.subheadline.weight(.bold))

            Toggle("日期与星期（周日=0 硬件校准）", isOn: $config.showDateAndWeekday)
                .font(.system(size: 13.5))
                .tint(GlacierTheme.accentBlue)
                .disabled(isCompiling)

            if config.layout != .photoMinimalTop {
                Divider().opacity(0.35)
                Toggle("今日步数（实时刷新）", isOn: $config.showSteps)
                    .font(.system(size: 13.5))
                    .tint(GlacierTheme.accentBlue)
                    .disabled(isCompiling)
                Divider().opacity(0.35)
                Toggle("实时心率 BPM", isOn: $config.showHeartRate)
                    .font(.system(size: 13.5))
                    .tint(GlacierTheme.accentBlue)
                    .disabled(isCompiling)
            }

            Divider().opacity(0.35)
            Toggle("手表电量百分比", isOn: $config.showBattery)
                .font(.system(size: 13.5))
                .tint(GlacierTheme.accentBlue)
                .disabled(isCompiling)

            Divider().opacity(0.45)

            HStack(spacing: 10) {
                Text("表盘名称")
                    .font(.system(size: 13.5, weight: .medium))
                    .frame(width: 68, alignment: .leading)
                TextField("Glacier Ice", text: $config.name)
                    .font(.system(size: 13.5))
                    .textFieldStyle(.roundedBorder)
                    .disabled(isCompiling)
            }

            HStack(spacing: 10) {
                Text("表盘 ID")
                    .font(.system(size: 13.5, weight: .medium))
                    .frame(width: 68, alignment: .leading)
                Text(config.faceID)
                    .font(.system(size: 13, weight: .semibold, design: .monospaced))
                    .foregroundColor(.secondary)
                Spacer()
                Text("不覆盖官方预设")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
            }
        }
        .glacierCard()
    }

    // MARK: - 5. Compile, Flash & Export Footer

    private var actionFooterCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let err = compileError {
                Label(err, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundColor(.red)
            }

            if let progress = app.ble.watchfaceUploadProgress {
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text(app.ble.watchfaceUploadStatus ?? "正在经 0055 通道写入手表…")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(GlacierTheme.accentBlue)
                        Spacer()
                        Text("\(Int((progress * 100).rounded()))%")
                            .font(.system(size: 12, weight: .bold, design: .monospaced))
                            .foregroundColor(GlacierTheme.accentBlue)
                    }
                    ProgressView(value: progress)
                        .tint(GlacierTheme.accentBlue)
                }
                .padding(10)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(GlacierTheme.accentBlue.opacity(0.08))
                )
            }

            Button {
                startCompile(action: .flashToWatch)
            } label: {
                HStack(spacing: 8) {
                    if isCompiling {
                        ProgressView().tint(.white)
                    } else {
                        Image(systemName: "applewatch.radiowaves.left.and.right")
                            .font(.system(size: 15, weight: .bold))
                    }
                    Text(isCompiling ? "正在编译 5A A5 表盘包…" : "编译并一键刷入 Redmi Watch 2")
                        .font(.system(size: 15, weight: .bold))
                }
                .foregroundColor(.white)
                .frame(maxWidth: .infinity, minHeight: 48)
                .background(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(GlacierTheme.accentBlue)
                )
            }
            .buttonStyle(.plain)
            .disabled(isCompiling || isLoadingPhoto || app.ble.watchfaceUploadProgress != nil)

            Button {
                startCompile(action: .exportBinary)
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "square.and.arrow.up")
                        .font(.system(size: 14, weight: .semibold))
                    Text("仅编译并导出 .bin 表盘包")
                        .font(.system(size: 14, weight: .semibold))
                }
                .foregroundColor(GlacierTheme.deepBlue)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(
                    RoundedRectangle(cornerRadius: 13, style: .continuous)
                        .fill(GlacierTheme.accentBlue.opacity(0.12))
                )
            }
            .buttonStyle(.plain)
            .disabled(isCompiling || isLoadingPhoto)

            Text("安全说明：仅通过小米原生 0xFE95/0x0055 表盘通道安装用户表盘，不触碰系统固件与 NFC 交通卡分区；可随时在手表或表盘列表删除。")
                .font(.system(size: 11))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .glacierCard()
    }

    // MARK: - Task-Safe Actions with Monotonic Request Tokens

    private enum CompileAction {
        case flashToWatch
        case exportBinary
    }

    /// 启动与父 Task 联动取消的后台计算任务（不捕获 View `self`，且 `cancel()` 立即向后台编译线程传播）
    private static func runDetachedCancellable<T: Sendable>(
        priority: TaskPriority = .userInitiated,
        operation: @escaping @Sendable () throws -> T
    ) async throws -> T {
        let worker = Task.detached(priority: priority) {
            try operation()
        }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    @MainActor
    private func cancelAllTasksAndResetBusyState() {
        photoRequestToken &+= 1
        previewRequestToken &+= 1
        compileRequestToken &+= 1
        photoLoadTask?.cancel()
        photoLoadTask = nil
        previewRenderTask?.cancel()
        previewRenderTask = nil
        compileTask?.cancel()
        compileTask = nil
        isLoadingPhoto = false
        isCompiling = false
    }

    private func handlePhotoSelectionChanged(_ newItem: PhotosPickerItem?) {
        photoRequestToken &+= 1
        let token = photoRequestToken
        photoLoadTask?.cancel()
        photoLoadTask = nil
        photoLoadError = nil
        guard let newItem else {
            isLoadingPhoto = false
            return
        }

        // 先废弃任何在途旧照片预览渲染，再清空旧已接受照片与预览，防止旧预览结果或旧照片回写覆盖
        previewRequestToken &+= 1
        previewRenderTask?.cancel()
        previewRenderTask = nil
        normalizedPhotoData = nil
        previewImage = nil

        // 在选择发生当下就切入写真主题，绝不在异步完成回调中劫持用户后续手动切换的主题
        config.theme = .customPhoto
        if config.layout == .stackedHero {
            config.layout = .photoMinimalTop
        }

        isLoadingPhoto = true

        photoLoadTask = Task { @MainActor in
            do {
                guard let rawData = try await newItem.loadTransferable(type: Data.self) else {
                    guard photoRequestToken == token, !Task.isCancelled else { return }
                    isLoadingPhoto = false
                    photoLoadError = "无法读取所选照片数据，请重新选择"
                    schedulePreviewRender()
                    return
                }
                guard photoRequestToken == token, !Task.isCancelled else { return }

                // 后台 ImageIO 降采样至 720px 并固化 EXIF 方向（48MP -> ~1.5MB）
                let normalized = try await Self.runDetachedCancellable(priority: .userInitiated) {
                    K65WatchfaceCompiler.downsamplePhotoForCanvas(data: rawData, maxPixelSize: 720)
                }

                guard photoRequestToken == token, !Task.isCancelled else { return }
                isLoadingPhoto = false
                if let normalized {
                    normalizedPhotoData = normalized
                    photoLoadError = nil
                    schedulePreviewRender()
                } else {
                    photoLoadError = "照片格式不支持或已损坏，请换一张图片"
                    schedulePreviewRender()
                }
            } catch {
                guard photoRequestToken == token, !Task.isCancelled else { return }
                isLoadingPhoto = false
                if error is CancellationError { return }
                photoLoadError = "照片加载失败：\(error.localizedDescription)"
                schedulePreviewRender()
            }
        }
    }

    private func schedulePreviewRender() {
        let cfg = config
        let photo = normalizedPhotoData
        previewRequestToken &+= 1
        let token = previewRequestToken
        previewRenderTask?.cancel()

        previewRenderTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 70_000_000)
            guard !Task.isCancelled else { return }
            let png = try? await Self.runDetachedCancellable(priority: .userInitiated) {
                K65WatchfaceCompiler.renderPreviewPNG(config: cfg, normalizedPhotoData: photo)
            }
            guard previewRequestToken == token, !Task.isCancelled else { return }
            if let png, let ui = UIImage(data: png) {
                previewImage = ui
            }
        }
    }

    private func startCompile(action: CompileAction) {
        compileError = nil
        guard !isLoadingPhoto else {
            compileError = "照片仍在处理中，请稍候"
            return
        }
        if config.theme == .customPhoto && normalizedPhotoData == nil {
            compileError = "请先从相册选择一张照片，或切换到其他主题"
            return
        }

        compileRequestToken &+= 1
        let token = compileRequestToken
        let cfg = config
        let photo = normalizedPhotoData
        isCompiling = true
        compileTask?.cancel()

        compileTask = Task { @MainActor in
            do {
                let compiled = try await Self.runDetachedCancellable(priority: .userInitiated) {
                    try K65WatchfaceCompiler.compile(config: cfg, normalizedPhotoData: photo)
                }
                guard compileRequestToken == token, !Task.isCancelled else { return }
                isCompiling = false
                lastCompiled = compiled
                if config == cfg, let ui = UIImage(data: compiled.previewPNGData) {
                    previewImage = ui
                }
                switch action {
                case .flashToWatch:
                    app.installCompiledWatchface(compiled)
                case .exportBinary:
                    showBinaryExporter = true
                }
            } catch {
                guard compileRequestToken == token, !Task.isCancelled else { return }
                isCompiling = false
                if case K65WatchfaceCompilerError.cancelled = error { return }
                compileError = error.localizedDescription
            }
        }
    }

    private func regenerateRandomFaceID() {
        let suffix = Int.random(in: 100_000...999_999)
        config.faceID = "659\(suffix)"
    }
}
