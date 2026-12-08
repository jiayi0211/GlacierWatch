# GlacierWatch — Redmi Watch 2 (K65) 原生 iOS 伴侣 App（适配 iPhone 17 Pro Max）

纯净、零广告、无小米云端账号依赖的原生 SwiftUI iOS 伴侣 App，融合**冰川磨砂天蓝主卡**与 **iOS 26 Apple Health Liquid Glass 视觉语言**，专为 Redmi Watch 2（`midr.watch.k65` / `v1.2.253`）与 **iPhone 17 Pro Max** 打造。

## 一、核心功能与固件实证能力全览

### 1. 苹果健康级「睡眠评分 + 压力 + 生命体征」（原生 11 项 HealthKit 直写）
- **睡眠评分三段环**：`时长 / 就寝 / 中断` 三项分值拆解 + 总结评语 + `睡眠 / 生命体征正常带` 双卡。
- **睡眠阶段渐变光带图**：完整写入 iOS 原生四分期 `asleepDeep` / `asleepCore` / `asleepREM` / `awake`（确定性 `HKMetadataKeySyncIdentifier` 幂等防重复）。
- **呼吸频率 & 睡眠心率胶囊区间图**：最高/最低白心圆点标注，直写 `respiratoryRate`、`heartRate`、`restingHeartRate`。
- **就寝规律 & 7 天每周提要**：13 日就寝时间基准线 + 过去 7 日平均睡眠柱图。
- **全天压力评分 & HRV 恢复带（K65 实证）**：压力三段环（放松/正常/偏高占比）+ 全天压力胶囊波动图 + HRV 恢复正常带（直写 `heartRateVariabilitySDNN`）+ **1 分钟冰川呼吸引导**（结束写入 `mindfulSession` 正念分钟）。
- **有氧适能与活力三环（K65 实证）**：`VO2max` 最大摄氧量（直写 `vo2Max`）、最大 MET、夜间血氧 SpO2、有效站立小时与最近运动记录。

### 2. 消息过滤 + 短信过滤（彻底告别手表乱震）
- **ANCS App 消息白名单（实证 `bleapi_notification_set_app`）**：内置从 K65 官方固件 `comp0` 提取的 **12 个真实 iOS Bundle ID**（电话、短信、微信 `com.tencent.xin`、美团外卖、企业微信、钉钉、支付宝、QQ、淘宝、京东、拼多多、抖音），一键切换「仅核心」或「屏蔽电商与短视频」。
- **iOS 原生短信垃圾过滤扩展（`MessageFilterExtension` / `IdentityLookup`）**：
  - 启用路径：**iPhone 设置 → App → 信息 → 未知与过滤信息 → 勾选 GlacierWatch**。
  - 支持**验证码/取件码强制白名单放行** + **自定义垃圾关键词拦截** + **App 内实时短信过滤模拟器**；命中的营销广告短信由系统直接静默归入垃圾信息，不会通过 ANCS 震动手表。

### 3. 手表深度控制
- **4 款实时联动表盘**（冰川极简 / 苹果模块 / 经典指针 / 健康三环）
- **Open-Meteo 自动天气推表**（免费免 API Key，自动取定位与气压）
- **手表实体侧键快捷自定义**（`ds_set_down_button`）、**iPhone 日历日程推表**、**闹钟增删开关**、**个人体能档案校准 VO2max**
- **iOS 原生 ANCS 通知/来电 + AMS 音乐控制复用**
- **协议与抓包实验室**（仅 `Debug` / `Release-Lab` 启用；`Release-AppStore` 构建自动移除）
- **NFC 交通卡保活与充值共存模式**：严禁对表执行解绑或恢复出厂设置；表内 eSE 交通卡平时离线照常刷闸机，需要充值或开卡时在控制页点「临时释放蓝牙去充值」，充完划掉官方 App 后台即可切回本 App。

---

## 二、Windows 无 Mac 自动云编译 `.ipa`（GitHub Actions → iPhone 17 Pro Max）

本工程零外部 SPM 依赖，推送到 GitHub 即可由 `macos-15` 自动构建包含主 App 与 `MessageFilterExtension` 的完整安装包：

```powershell
cd C:\Users\29986\.gemini\antigravity\scratch\redmi-watch2\GlacierWatch
git init
git add .
git commit -m "Initial GlacierWatch iOS companion app"
git branch -M main
git remote add origin https://github.com/<你的用户名>/GlacierWatch.git
git push -u origin main
```

1. 打开仓库 **Actions** 页面，等待 `Build GlacierWatch iOS IPA` 完成（约 2–3 分钟）。
2. 在底部 **Artifacts** 下载 `GlacierWatch-Release-Lab`，得到 `GlacierWatch-Release-Lab.ipa`。
3. 传到你的 **iPhone 17 Pro Max**，用 **ROOTshell 自签安装**：
   - **重要提示（自签扩展与权限）**：如果自签证书为个人定制证书（含 HealthKit + App Group 权限），请直接签整个 `.ipa`（含 `MessageFilterExtension` 短信过滤扩展）；若签名工具提示不支持多扩展，可在自签工具里选择只签主 App 或保留 HealthKit 权限。
4. 安装后在 **iPhone 设置 → 健康 → 数据访问权限与设备 → GlacierWatch** 确认权限开启；并在 **设置 → 蓝牙 → Redmi Watch 2 (`i`)** 开启 **共享系统通知** 激活原生 ANCS/AMS。

---

## 三、后续正式上架 App Store

真机联调稳定后，在 GitHub Actions 手动触发工作流并选择 **`Release-AppStore`**（自动裁剪协议实验室），改好 `project.yml` 中的专属 `PRODUCT_BUNDLE_IDENTIFIER`，备齐实拍蓝牙连接演示视频与静态隐私政策网址即可提审。

---

## 四、当前进度、已知问题与全盘计划

详见 [ROADMAP.md](ROADMAP.md)。
