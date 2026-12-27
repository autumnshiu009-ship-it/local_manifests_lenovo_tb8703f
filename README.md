# Lenovo P8 (TB-8703F / TB-8703N) — LineageOS 22.2 (Android 15) Source Manifest & Patches

联想 P8（`TB-8703F` APQ8053 Wi-Fi 版 / `TB-8703N` MSM8953 LTE 版，3 GB RAM / 16 GB eMMC，锁 Bootloader）的 **LineageOS 22.2（Android 15）** 完整可复现源码清单、上游补丁与构建/刷机/TWRP 补签脚本。

基于 [DeclanShao](https://github.com/DeclanShao) 的 `TB-8703N`（`lineage-20.0`）设备树与内核适配迁移而来，主要特性（build103）：
- **平板多任务原生卡片菜单交互升级（build103）**：针对平板 2×2 多宫格同屏多卡场景，将单应用操作「**分享**」与「**锁定 / 解锁**」原生集成至每张任务卡片左上角 `[ 应用名 ⌄ ]` 下拉菜单（联动「屏幕截图 / 分享 / 锁定」设置开关，直接精确作用于该张卡片对应应用），已锁定卡片标题栏实时显示 Material 锁图标且自动隐藏「清除」并免疫上滑与全局清除；多任务底部操作栏精简为单一居中全局「**清除全部**」胶囊（同时保留关闭/开启悬浮任务栏三层防遮挡排版）；同步更新「设置 → 最近任务界面」文案
- **原生「壁纸与个性化」与桌面设置统一融合、28 种完整图标形状、最近任务全面修复与平板任务栏适配（build102）**：将桌面与主屏幕设置整合进原生 LineageOS「壁纸与个性化」（`packages/apps/ThemePicker`），设置首页仅保留单一「壁纸与个性化」入口，「主屏幕」标签页直接内置 9 组桌面设置入口；原生「形状」选择器修复默认圆形预览并实时同步系统 `config_icon_mask`（`pk2.c()` + `i53.e()`），整合全部 8 种系统覆盖层与 20 种 Lawnchair 内置形状（含精确苹果连续曲率 **iOS 风格**、**三星风格**、直角方形、圆柱、鹅蛋、六/八边形、菱形、四/七瓣曲奇、花朵、四叶草、猫耳等共 **28 种**，均有 6 图标实时预览）；彻底修复平板最近任务底部 4 枚快捷按钮（屏幕截图/分享/锁定/清除全部）不可见、半透明最近任务背景（`OverviewState.getWorkspaceScrimColor() → Ll10.E`）与异步 StackBlur 桌面壁纸模糊（自动授权 `OP_MANAGE_EXTERNAL_STORAGE`、0 逐帧 GPU 开销）；新增 `DeviceProfile.getOverviewActionsClaimedSpace()` 与 `OverviewActionsView.updateActionBarPosition()` 动态适配——关闭任务栏时按钮距底边 28 dp 且多任务网格上移居中保持匀称间距，开启平板悬浮任务栏时按钮自动抬升至任务栏上方 12 dp、任务网格同步上移实现三层零重叠，并补全 `createTaskbarRootLayout` / `removeTaskbarRootViewFromWindow` 使任务栏 `0 ↔ 1 ↔ 0` 热切换零 SystemUI 崩溃；移除显示设置中重复的小白条开关及冗余文案
- **全系统性能优化：8 核心包 AOT 守护、相机懒加载 HAL、WMShell 零刷屏、GPU 下限校正与 3 GB 内存减负（build100）**：`p8_perf.sh`（v7）开机守护 8 个核心热路径包全量 `speed` AOT（`Lawnchair`/`SystemUI`/`Settings`/`Via`/`PinyinIME`/`Aperture`/`DocumentsUI`/`P8Performance`）、提高 `CachedAppOptimizer` 全量压缩阈值（24 MB / 12 MB delta）并一次性停用冗余常驻包 `seedvault`/`devicediagnostics`；`frameworks/base`（`ShellProtoLogGroup`）关闭 10 个高频 WMShell 组默认 logcat 拼接；切换 AOSP `android.hardware.camera.provider@2.4-service-lazy` + `ro.camera.enableLazyHal=true` 并移除开机强制拉起，实现相机 HAL 与 `mm-qcamera-daemon` 真按需懒加载（空闲省 43–56 MB RAM）；`p8_apq_trim.sh`（v4）补全禁用 Wi-Fi 机漏网的 7 个蜂窝/紧急广播包（LTE 8703N 不受影响）；`powerhint.json` 校正亮屏 GPU 默认下限为 320 MHz（档位 6）并去除 80 ms 抖动的 `DISPLAY_UPDATE_IMMINENT`（保留 `INTERACTION`/`LAUNCH`/`EXPENSIVE_RENDERING` 650 MHz 升频）。TB-8703F 默认均衡模式实测通知栏下拉掉帧 **25.60% → 13.27%**（p95 `105 → 65 ms`），90 Hz 主屏与抽屉滚动均 **0.00% jank**，Via 冷启动 **1,242 → 718–751 ms**，开机空闲 `MemAvailable` **1,519 MB / SwapUsed 0 KB**，0 P8 AVC
- **原生系统设置全量替换桌面设置、手势修复、90 Hz 桌面深度流畅化与全系统验收（build99）**：将主屏幕布局、图标与主题、Dock 栏与任务栏、应用抽屉、隐藏应用、文件夹、资讯一览、桌面手势、最近任务与 JSON 备份恢复全部原生移植至「设置 → 桌面与主屏幕」（9 个 Material 3 子页 + `content://app.lawnchair.nightly.grid_control` 实时桥接），长按桌面直跳原生设置，`<component-override>` 隐藏多余抽屉图标；修复双击息屏 Binder 码错位（`0x3c → 0x3d`）、上下滑 48 dp 位移触发、应用抽屉透底重影、无 Lawnicons 时莫奈主题图标自动复位、Taskbar 重复窗口崩溃与 `0 ↔ 1 ↔ 0` 双向热切换，以及 APQ8053 Wi-Fi 版 `com.android.se` 每分钟 ANR 循环；默认关闭大屏悬浮 Taskbar（可热开关）回归 3 层纯硬件 SDE `DEVICE` 直出，叠加壁纸自动预旋转、壁纸缩放 0-IPC 短路、`Paint` 兼容性检查缓存、剥离 12 个热点类高频 `Log.d`、主桌面常驻 `/foreground` 8 核 + UIFirst UX、AOT `speed` 守卫与 GPU 650 MHz / 450 ms 提频；TB-8703F 真机实测主屏滑动掉帧 **0.33%**（p95 9 ms）、抽屉纯滚动 **0.30%**、抽屉开合 **2.85%**、最近任务 **6.73%**，0 崩溃、0 ANR
- **桌面 / 多任务掉帧修复（build98）**：SurfaceFlinger 从过紧的 WorkDuration 回退 AOSP PhaseOffsets（`debug.sf.use_phase_offsets_as_durations=0`），解决 Adreno 506 上 app+SF 预算超 90 Hz 单帧 VSYNC 导致的回绕与漏帧；TB-8703F 真机 A/B 实测 90 Hz 多任务 janky 由 58.5% 降至 26.8–29.0%，抽屉 janky 由 74.1% 降至 36.4–37.0%，60 Hz 同步大幅改善
- **原厂级杜比与流畅度优化（build95/96）**：修复重复挂载 DAP 导致的破音并恢复原厂 `acdb_id=15` 扬声器路径与 20 段调音，取消 `-6 dB` 上限、关闭 `compressed_offload` 硬件直通使全部媒体经杜比处理；新增独立 Material 3 `P8Dolby`（实时 20 段频谱、频谱滑动均衡器、4 档 IEQ）；Lawnchair 改为 AOT `speed` 预编译、松手后续频 `350 ms`、调优 GPU/CPU 频点与后台进程上限；APQ Wi-Fi 版停用基带服务并优化息屏空闲降频
- **自动隐藏顶部窗口把手与底部手势条（build97）**：新增 `Settings.Secure p8_auto_hide_handle_bars`（默认开启）与「设置 → 显示」开关，无触控 3 秒后淡出桌面顶部把手和底部手势条，触摸立即恢复
- **深度休眠修复与动态 Wi-Fi BMPS（build94）**：禁用 `PMI8950 v2.0` 失效的 `pmi8950_vadc`（`0x3100`）与 `chg-temp-adc` 温区，消除 `qpnp_vadc_suspend_noirq` 返回 `-EBUSY` 导致整机无法深度休眠的问题；Prima Wi-Fi 驱动将 BMPS 严格绑定到系统 `SETSUSPENDMODE 1/0`（亮屏/低延迟锁保持 Full Power ~1.1 ms，息屏自动启用 BMPS + DTIM 3 省电）
- **低延迟串流全链路优化（build93）**：`ACodec::setLowLatency` 桥接旧高通 OMX 私有扩展 `OMX.QTI.index.param.video.LowLatency` 并补全 `media_codecs` `low-latency` 能力与 1920×1200 解码上限；内核 `vidc_3x` 在低延迟解码下锁定 `VIDC_TURBO` 频率与满 DDR 带宽投票；Prima Wi-Fi 关闭 `BMPS`/Early-Termination/RRM/FastRoam、修正 `gDataInactivityTimeout=255`，并提升 `VosTXThread`/`VosRXThread` 调度优先级与 BORE 豁免
- **Android 15 后台冻结与内存压缩（build81/82）**：内核回移 cgroup v2 freezer 与 `BINDER_FREEZE`、`MADV_COLD`/`MADV_PAGEOUT` + `process_madvise`（`PTRACE_MODE_READ_FSCREDS` + `CAP_SYS_NICE` 权限语义）；设备树启用 Cached Apps Freezer、CachedAppOptimizer 压缩与 `per_app_memcg`，ZRAM 提升至 2048 MB 并调优 LMKD PSI 阈值与 ART 堆参数
- **蓝牙音频 HAL 修复（build81）**：HIDL audio service 不再初始化 `/dev/vndbinder`（Android 15 共享 `ProcessState` 单例会劫持 `libbinder_ndk`），恢复 AIDL Bluetooth Audio Provider 注册与 A2DP（LDAC 96 kHz/32-bit 实测）
- **原厂 Dolby DAP + P8Dolby 与音频/显示修复（build78/80）**：恢复原厂 P8 DAX3 20 段调音（build95 起取消扬声器 `-6 dB` 上限并改为独立 Material 3 `P8Dolby` 应用），内置常驻 `P8Dolby` 并挂入设置声音入口（build87 起界面重做为与 LineageOS 设置一致的 Material 3 风格：动态取色、卡片与整行开关、Material Slider 20 段均衡器与预设下拉）；耳机/扬声器共用 HPH 功放时保持耳机输出并加入 1.2 秒插孔断开去抖；`debug.sf.force_client_composition` 修复下拉通知栏分块闪烁
- **Android 15 / LineageOS 22.2**（Linux 4.9.337，Clang 19 编译，`CONFIG_CC_STACKPROTECTOR_STRONG=y` 强栈保护）
- **8703F / 8703N 双机型统一兼容**：完整保留双设备树与 8703N 电话/短信/LTE/IMS/CNE/DPM/IPA 组件，通过 `move_files.sh`、`init_msm8953` 与 `init.p8.rc` 按 `ro.boot.baseband=apq/msm` 自动区分（8703F 保持零 `ALLOW_DATA` 重试）；build87 起 APQ8053（Wi-Fi 版）首次开机停用未使用蜂窝/IMS/CNE/DPM 包（不删除，LTE 版不受影响）、释放 106 MiB modem 保留内存并禁止已禁用持久化进程自动重启，相机守护进程随相机 provider 按需启停
- **内核内置 KernelSU-Next 4.9.337 Root**：内置 `KernelSU-Next v3.4.2-legacy`（UAPI 5，Manual Hook，修复 Linux 4.9 `avc_ss_reset` `seqno=0` 缓存失效隐患，`SELinux Enforcing` 0 AVC 拒绝），预置官方 Manager v3.4.2 用户应用
- **内置 Android 15 原生网络定位与 GPS 修复**：新增开源系统特权服务 `P8NetworkLocation`（`gs-loc-cn.apple.com` 多 Wi-Fi BSSID 加权室内定位 ~21 m + `BigDataCloud` 中文逆地理编码与 IP 兜底，零 GMS / 零 API Key），并修复 P8 2016 基带 `GPS_LOCK=0`、`XTRA2`（`xtra2.bin` + `XTRA_VERSION_CHECK=2`）、`ntp.aliyun.com` 与 `supl.qxwz.com`
- **真 60 Hz ↔ 90 Hz 动态双刷新率切换**：内核 MDSS VFP DFPS + splash 阶段冷锁 DSI PLL + HWC 2.1 双物理模式 + 1.2 秒静止降 60 Hz / 1.2 秒触控升 90 Hz / 1 秒物理降频防抖（消除抖音短视频 60↔90 频闪）+ 设置「流畅画面」开关；build83 起忽略第三方应用悬浮窗（`TYPE_APPLICATION_OVERLAY`）重绘对空闲计时器的重置，Scene 悬浮窗常驻时静止仍可降 60 Hz；无触控 1.2 秒后即使视频类应用持续按 vsync 重绘（如 Bilibili 播放）也会进入空闲降 60 Hz（显式帧率投票优先）；build84 在 设置→显示 新增「动态刷新率」开关（开启：自动 60↔90 Hz；关闭：锁定 90 Hz；关闭「流畅画面」时固定 60 Hz 且开关置灰不可用）
- **应用启动控制、显示性能与内嵌控制界面（build85/86/89/92）**：后台与自启动管理（自启动/关联启动白名单制，后台运行复用 AppOps）和显示性能管理（90 Hz 高刷白名单 + 80% 默认 / 70% 极速 / 100% 原生三档渲染分辨率，核心系统组件硬豁免保持 100%）；build89 起性能档位、权限管理、刷新率/分辨率与杜比控制界面全部内嵌到 Settings / PermissionController（移除旧独立入口应用），保留性能 QS 磁贴、开机恢复与常驻 Dolby DAX3 引擎；build92 修复应用控制广播/Provider 门控、白名单与 Doze/UID 同步、异步停止/图标加载、Dolby 调音保留/恢复及 QS 磁贴入口，默认渲染缩放仅作用于游戏；90 Hz 默认允许当前桌面、SystemUI、Settings 及白名单应用，非 Activity 窗口（Taskbar、悬浮窗、壁纸等）的刷新率请求不再把整屏锁到 60 Hz，IME 可见、1200 ms 冷启动窗口或温控 MODERATE 以上时压回 60 Hz；build87 起关闭「动态刷新率」且开启「流畅画面」时所有应用固定 90 Hz（覆盖白名单并绕过冷启动/IME 软限制，仅保留温控兜底）；`soong_build` 内部环境固定 `GOMEMLIMIT=7GiB GOGC=50`
- **UIFirst、One Mind 调度、超频与 Lawnchair 16（build88–92）**：内核加入前摄 EEPROM 匹配（build88）、CPU/GPU OC v2、Boeffla wakelock 过滤与 BORE 调度（build89）、2304–2496 MHz OPP 与触控滚动 Boost（build91）、OPPO UIFirst lite / Binder UX 继承 / 510 MHz GPU Boost（build92）；设备树启用 BFQ I/O 权重、校准 90 Hz `WorkDuration`、修复触控空闲降频防抖与锁屏密码界面强制 LatinIME，并内置 Lawnchair 16 Quickstep 桌面替代 Trebuchet；框架与设置新增 `P8UiFirstManager`、One Mind 冻结/回收、唤醒/wakelock 控制与 Material 3 智能调度引擎设置界面
- **完整 USB HAL 1.3-basic（Micro-USB）**：使用 `android.hardware.usb@1.3-service.basic` 与修正的 RNDIS PID，Android 15「USB 偏好设置」MTP / RNDIS / MIDI / PTP 全部可切换
- **完整 AIDL Power & Thermal HAL**：`power-libperfmgr` + `thermal-legacy-um`（MSM8953/APQ8053 传感器表 + `case-therm-adc` PM8953 VADC 热敏修复 + 15 段 `thermal-engine.conf`）
- **配套修复版 `Sign Boot` TWRP 工具链**：提供 `scripts/fix_boot_sign.sh`、`scripts/p8-build-twrp-signboot.sh` 与修复零填充 `sig_off` 缺陷的 `scripts/p8-boot-artifacts.sh`

---

## 仓库清单（`lineage-22.2` 分支）

| 路径 | 仓库 |
|---|---|
| `device/lenovo/TB8703F` | [android_device_lenovo_TB8703F](https://github.com/autumnshiu009-ship-it/android_device_lenovo_TB8703F) |
| `device/lenovo/msm8953-common` | [android_device_lenovo_msm8953-common](https://github.com/autumnshiu009-ship-it/android_device_lenovo_msm8953-common) |
| `kernel/lenovo/msm8953` | [android_kernel_lenovo_msm8953](https://github.com/autumnshiu009-ship-it/android_kernel_lenovo_msm8953) |
| `vendor/lenovo/TB8703N` | [android_vendor_lenovo_TB8703N](https://github.com/autumnshiu009-ship-it/android_vendor_lenovo_TB8703N) |
| `vendor/lenovo/msm8953-common` | [android_vendor_lenovo_msm8953-common](https://github.com/autumnshiu009-ship-it/android_vendor_lenovo_msm8953-common) |

另有 52 个极简上游补丁（覆盖 16 个仓库）位于本仓库 [`patches/`](patches/)（涉及 `build/blueprint`、`build/soong`、`device/qcom/sepolicy-legacy-um`、`frameworks/av`、`frameworks/base`、`frameworks/native`、`hardware/interfaces`、`hardware/lineage/interfaces`、`hardware/qcom-caf/msm8953/audio`、`hardware/qcom-caf/thermal-legacy-um`、`hardware/qcom/wlan`、`packages/apps/Settings`、`packages/apps/ThemePicker`、`packages/modules/Permission`、`system/libhidl`、`vendor/lineage`）。

---

## 同步与构建步骤

### 1. 初始化并同步 LineageOS 22.2 + 本地清单
```bash
mkdir -p lineage-22.2 && cd lineage-22.2
repo init -u https://github.com/LineageOS/android.git -b lineage-22.2 --git-lfs
mkdir -p .repo/local_manifests
curl -fsSL https://raw.githubusercontent.com/autumnshiu009-ship-it/local_manifests_lenovo_tb8703f/main/local_manifest.xml \
  -o .repo/local_manifests/tb8703f.xml
repo sync -c -j$(nproc) --force-sync --no-clone-bundle --no-tags
```

### 2. 应用 52 个上游补丁
```bash
git clone https://github.com/autumnshiu009-ship-it/local_manifests_lenovo_tb8703f.git /tmp/p8-manifest
/tmp/p8-manifest/apply-patches.sh "$PWD"
```

### 3. （可选）配置私有 `release-keys` 签名
> 本仓库**不包含任何私钥**。若需 `ro.build.tags=release-keys`，按 LineageOS 规范在 `vendor/lineage-priv/keys/` 生成密钥并创建 `vendor/lineage-priv/keys/keys.mk`：
> ```makefile
> PRODUCT_DEFAULT_DEV_CERTIFICATE := vendor/lineage-priv/keys/releasekey
> ```
> 并将 `releasekey.{pk8,x509.pem}` 同时复制一份为 `testkey.{pk8,x509.pem}`（供 `sepolicy/private/keys.conf` 读取）。

### 4. 开始编译（需 JDK 21）
```bash
source build/envsetup.sh
breakfast TB8703F
mka bacon -j4
```

### 5. 锁 BL 设备追加原厂 `boot.sig` 并刷机
> **重要**：联想 P8 锁 BL 机器严禁直接刷未追加原厂 1,320 B `boot.sig` 的 `boot.img`（`aboot` 在头部 `sig_off` 处校验 ASN.1 `0x30`，缺签或零填充错位将进 900E）。请从官方固件/备份提取 `boot.sig`（经验证 8703F 与 8703N `boot.sig` 逐字节一致），配合 `scripts/p8-boot-artifacts.sh` 生成签名 boot（或在打包好的 `Sign Boot` TWRP 中点击 `Advanced → Sign Boot`）：
```bash
# 生成 boot-signed-<tag>.img（请指定你自己的 BOOT_SIG 路径）
BOOT_SIG=/path/to/boot.sig ./scripts/p8-boot-artifacts.sh <tag> out/target/product/TB8703F/P8-8703-*.zip

# TWRP 下安全分块校验刷机（Linux；首次刷机或跨签名需追加 --wipe-data）
./scripts/p8-flash.sh rom out/target/product/TB8703F/P8-8703-*.zip out/boot-signed-<tag>.img --reboot
```

> Windows 用户可将 `scripts/一键刷机.bat` 与 `scripts/p8-flash-win.ps1` 与刷机包放在同一目录双击运行（支持自动检测并完成 832 MiB Treble `vendor` 分区扩容、分块推送、原厂 `boot.sig` 偏移校验、SHA256 回读验证，以及 9008 模式按实机 GPT 写入配套 TWRP）。另有纯 9008 一键线刷脚本 `scripts/p8-flash-9008-win.ps1`（配套 9008 包使用时重命名为 `p8-flash-win.ps1` 与 `一键刷机.bat` 同目录：自动安装 WHQL 高通驱动、按实机 GPT 扩容 `vendor`、写入预格式化空白 ext4 `cache` 镜像并直刷 TWRP / `boot` / `vendor` / `system`，写入 `vendor` 后还会按识别出的芯片型号自动应用 `images/vendor-8703n-patch.img` 或 `vendor-8703f-patch.img`，将对应 GPU ZAP 固件部署到 `/vendor/firmware/` 并处理 APQ 版 telephony 配置；安装/替换驱动或关闭 USB 休眠后会暂停提示重新插线进入 9008，支持旧的小容量 `vendor` 自动扩展及 GPT 槽位扩展，Firehose 分块按 256 KiB 协商、底层 64 KiB 切片写入，无法自动识别芯片型号时会要求明确选择机型或安全中止）。

## 9008 一键线刷实测结论（2026-12-23）

最终版纯 9008 线刷包已在 **Lenovo TB-8703F（APQ8053 Wi-Fi 版）** 上完成真实硬件端到端验证（Windows 11 10.0.26300 + Windows PowerShell 5.1，9008 端口 `COM5`）：

- 测试包 `P8-8703-LOS22.2-build96-线刷包-9008一键刷机.zip` SHA256：`fa614173a682f36a7a3b593aff99034028d0769a2b3f703997fb774a1b620633`
- Sahara 自动识别 `HW_ID=0x000660E100000000` → TB-8703F，自动下发 8703F 引导（90 块 / 351,908 字节），`DONE_RESP status=0`
- Firehose 配置成功：`MaxPayloadSize=262144` 字节、`SectorSize=512`，原机 GPT 已自动备份
- `boot`、`recovery (TWRP)` 写入后硬件 SHA-256 校验一致；`vendor` 写入完成并自动部署 TB-8703F 的 GPU ZAP 固件布局补丁
- `system`（2,236 MiB）写入 100%；`cache` 256 MiB 空白 ext4 写入并校验魔数 `0xEF53`；`misc` / `userdata` 引导头清空；刷后 GPT 与 `sbl1` 完整性校验通过并自动重启
- **首次开机等待时间约 3 分钟**（实测自动重启后约 3 分钟 Windows 枚举到 `Lenovo TB-8703F` MTP 设备并进入 LineageOS 22.2 build96；慢的话建议按 5 分钟预留），成功进入系统，未卡 Lenovo Logo、未回退 TWRP
- 说明：本次测试机原有 `vendor` 已为 832 MiB，未触发自动扩容分支；GPT 解析、旧小容量 `vendor` 扩展、槽位扩展到 128 及 1 MiB 对齐空隙等边界逻辑另行通过合成 GPT 测试验证
- 注意：`scripts/p8-flash-9008-win.ps1` 自 build103 起已同步更新为 build103 镜像校验哈希（`vendor.img` / `vendor-8703f-patch.img` / `vendor-8703n-patch.img`，与 build103 线刷包内置版本逐字节一致）；build96 及更早线刷包请使用对应历史提交中的脚本

## build103 发布包与校验（2026-12-26）

| 发布包 | 大小 | 适用对象 |
| --- | ---: | --- |
| `P8-8703-LOS22.2-build103-卡刷包-TWRP升级.zip` | 1.11 GiB | **已刷过本系列的老用户**，TWRP 内保留数据升级（内含一步到位 ROM，已内置签名 boot） |
| `P8-8703-LOS22.2-build103-线刷包-9008一键刷机.zip` | 1.16 GiB | **原厂 6.0 / 未扩容 / 变砖**机器全新刷入（会清空数据），内置 WHQL 9008 驱动、自动安全扩容 `vendor` 与 8703F/N 机型固件适配 |

主要文件 SHA256：

- **卡刷外层压缩包** `P8-8703-LOS22.2-build103-卡刷包-TWRP升级.zip`：
  `70bbb848b2040c563c62a5074a3c912b6dd6e15801983e2b18b4ac3a0a4dffe0`
- **9008 线刷外层压缩包** `P8-8703-LOS22.2-build103-线刷包-9008一键刷机.zip`：
  `b368ab3a11e0fce9e70aad9e3a1ab922f8c97140dcd0580ec960fa139bb031dc`
- `P8-8703-20261226-build103.zip`（卡刷包内一步到位 ROM，已内置原厂签名 boot 并以 `release-keys` 签名）：
  `15782a7a910b7f51e7572e649fdedd42fc6503ba11924a9ace78e4895104d79d`
- `boot-signed-103.img`（含原厂 1,320 B `boot.sig`，救援备用；较 build96 已更新 650 MHz 触控 GPU 提频）：
  `5cd287a8ebb42d3e8a85e8c6976deb220986db1f0d85ef75e1fc6c52faf1ea1d`
- `twrp-3.7.1_12-0-treble-signboot-signed.img`（配套签名 Treble TWRP）：
  `474374eedc0686f920fa01a83f7163e4de9ace72efdc08f255c913b48d2f9dea`
- 9008 线刷包内关键镜像（已通过 `e2fsck -fn` 与固件布局校验）：
  - `images/system.img`：`b78821849a9bc9d57f5eedfdba64cc83306b765383c01028e806bd50dbb89f94`
  - `images/vendor.img`：`2c2a3ee06cb094964eb4709e6f994681053250c907978fc62cf55da6363a261c`
  - `images/vendor-8703f-patch.img`：`f3965a07a931449da442500c4faacfe9564bd3012f4c37ab072e5f817e6992e5`
  - `images/vendor-8703n-patch.img`：`fdbe7f6742fe6ec1672f57c8129ee1f49eb32b864fca86a4159ccf5d63890eb5`

完整更新说明见 [docs/build103-announcement.md](docs/build103-announcement.md)。

## 许可证
本仓库内的脚本、清单与独立补丁采用 [Apache License 2.0](LICENSE) 发布；各上游项目补丁同时遵循其所属上游仓库原有许可证。

## 致谢
- [LineageOS](https://github.com/LineageOS)
- [DeclanShao](https://github.com/DeclanShao)（TB-8703N 设备树、内核与 vendor blobs 基础）
