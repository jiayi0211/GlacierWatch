# GlacierWatch 项目状态、已知问题与全盘计划

> 适用设备：**Redmi Watch 2 (`midr.watch.k65` / `M2102W1` / 固件 `v1.2.253`)**  
> 目标定位：**不改硬件、不刷固件**，通过 iPhone 原生 App 在手机端 **99% 替代小米运动健康**；仅在需要给手表 NFC 公交卡在线开卡/充值时临时切回小米运动健康。

---

## 一、已完成工作

### 1. 阶段 1：`0053` 原始健康档案解析与信号精算（`62ce5e0`）
- 实现 `0053` 健康档案拉取与解析（[XiaomiActivityParsers.swift](GlacierWatch/Services/Activity/XiaomiActivityParsers.swift)）。
- 实现 [HealthSignalRefinementEngine.swift](GlacierWatch/Services/Activity/HealthSignalRefinementEngine.swift)：血氧离散过滤、Type 1 RR 间期零值断点保护与 HRV（SDNN/RMSSD）计算、多源睡眠融合基础框架。

### 2. 阶段 2：表盘编译与表盘下发（`5a0894f`、`9468200`）
- 实现 Glacier Watchface Studio K65（`5A A5 34 12`）表盘编译器与 `0055` 表盘传输。
- 完成闹钟同步、地图导航 UI 等基础控制能力。

### 3. 数据来源隔离与单向 Apple 健康写入（`fbdc6a8`、`9e55c3e`、`4afc55e`，已发布 `v2.3.2-k65`）
- **手表端独立展示 + 单向写入 Apple 健康**：UI 严格展示手表同步数据，不再将 Apple 健康数据回读混入 UI。
- 增加 `0053` 全量列表回退与多夜睡眠（含白天小睡）独立保留。

### 4. 阶段 3：K65 `v1.2.253` 固件实证同步、后台保活与双向闹钟（本地已提交 `9e12e97`）
- **CoreBluetooth 状态恢复与自动重连**，后台 1Hz 采样暂停/恢复。
- **HealthKit 冷启动授权与锁屏（BFU 安全）持久化写入队列**，按天隔离、单调同步版本号防旧数据回退。
- **纯手表 28 天个人基线**与 `ManualSamples` v1 (`0xE0`) 支持。
- **K65 双向闹钟协议（`17,0/1/2/4/5`）**与 App 内编辑界面。
- 增加 `corruptedFileDetails` 损坏文件诊断信息。

### 5. 睡眠评分诚实性修复与手机端估算分期（本地已提交 `57fb198`）
- **定位无原厂睡眠分期的根本原因**：通过 K65 `v1.2.253` 固件字符串取证，手表仅在 `/Sleepm/mis%d` 记录原始心率/血氧/体动；深睡/浅睡/REM 由小米运动健康在手机或云端计算后经 `phone_set_sleep_result` 回写手表。脱离小米运动健康时，`SleepDetails` 仅含入睡/起床事件与心率。
- **修复虚高评分**：无夜间清醒/中断证据时不再默认给出「夜间中断 20/20」，改为显示 `--` 并按其余 80 分等比折算总分；不再对无分期记录标注「手表原厂」。
- **新增手机端睡眠分期估算器**（[GlacierSleepStager.swift](GlacierWatch/Services/Activity/GlacierSleepStager.swift)）：基于心率、RR/RMSSD（若存在）与步数体动估算清醒/深睡/浅睡/REM，严格隔离于 `estimatedSegments`，界面明确标注「GlacierWatch 估算」，**绝不写入 Apple 健康**。

---

## 二、仍然存在的问题与边界约束

1. **阶段 3 与睡眠估算代码尚未在真机/Xcode 环境编译验证**
   - 本地开发机无 Swift 编译器，目前仅通过静态规则脚本（179/179 项）与多轮代码审查；需通过 GitHub Actions `macos-15` 编译双目标（`GlacierWatch` 与 `GlacierWatchFreeSign`）并在 iPhone 真机实测。
2. **手机端估算分期参数尚未经 K65 真机数据校准**
   - `GlacierSleepStager` 当前使用经验阈值与近似比例目标，尚未用真实 `0053` 睡眠原始档案进行回放调优；且结果仅在 App 内展示，尚未回写手表端。
3. **夜间呼吸频率等字段覆盖率待真机确认**
   - 真机截图显示夜间呼吸频率为 `--`，需结合真机导出的 `0053` 日志确认 `streamPacketCounts` 中实际包含的包类型（如 type 10 呼吸率、type 1 RR、血氧采样）。
4. **硬件与固件硬边界（无法绕过）**
   - Redmi Watch 2 固件受安全启动与签名保护，无法自研固件或线刷第三方固件；所有功能均在手机端与官方蓝牙协议层实现。
   - **NFC 公交卡**开卡与在线充值仍必须临时切回小米运动健康（平时离线刷卡不受影响）；协议层**严禁发送 `(8,5)` 删除手表数据指令**，确保与小米运动健康及表内 NFC 卡安全共存。
5. **产品范围取舍**
   - 暂不做天气推表扩展优化与桌面小组件（Widget）。

---

## 三、全盘计划（Roadmap）

### Phase A：编译验证与真机闭环（当前优先）
- [ ] 推送代码并运行 GitHub Actions，验证 `GlacierWatchFreeSign` 与 `GlacierWatch` 双目标构建通过。
- [ ] 真机安装实测：阶段 3 后台 BLE 重连、锁屏 HealthKit 队列、K65 双向闹钟、睡眠估算 UI 展示。
- [ ] 收集真机脱敏 `0053` 原始档案与日志，核对 `streamPacketCounts` 并校准 `GlacierSleepStager` 参数。

### Phase B：K65 睡眠与健康体征完善
- [ ] 根据真机 `0053` 数据排查并完善呼吸频率、夜间血氧、RR/HRV 的覆盖展示与边界处理。
- [ ] 评估实现安全的 `phone_set_sleep_result` / `fitness_sync_sleep_result` 睡眠结果回写手表（需先明确协议格式并确保不影响 NFC 与原厂共存）。

### Phase C：99% 替代小米运动健康的日常体验打磨
- [ ] 完善运动记录同步、详情展示与异常文件恢复体验。
- [ ] 持续验证 28 天个人基线（静息心率、HRV、负荷）长期积累稳定性。
- [ ] 优化日常控制项（表盘、闹钟、消息过滤与通知白名单）。

### Phase D：长期维护与发布准备
- [ ] 保持零小米云端依赖、Swift 5.0 / iOS 16+ 双目标兼容与静默安全护栏。
- [ ] 如后续需上架 App Store，使用 `Release-AppStore` 变体自动裁剪协议实验室并补全合规信息。
