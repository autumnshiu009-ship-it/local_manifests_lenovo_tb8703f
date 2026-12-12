# Lenovo P8 (TB-8703F) — LineageOS 22.2 (Android 15) Source Manifest & Patches

联想 P8（`TB-8703F`，WiFi-only，APQ8053 / MSM8953，3 GB RAM / 16 GB eMMC，锁 Bootloader）的 **LineageOS 22.2（Android 15）** 完整可复现源码清单、上游补丁与构建/刷机脚本。

基于 [DeclanShao](https://github.com/DeclanShao) 的 `TB-8703N`（`lineage-20.0`）设备树与内核适配迁移而来，主要特性：
- **Android 15 / LineageOS 22.2**（Linux 4.9.337，Clang 19 编译，`CONFIG_CC_STACKPROTECTOR_STRONG=y` 强栈保护）
- **真 60 Hz ↔ 90 Hz 动态双刷新率切换**（内核 MDSS VFP DFPS + splash 阶段冷锁 DSI PLL + HWC 2.1 双物理模式 + 3 秒静止降 60 Hz / 3 秒触控升 90 Hz / 2 秒物理降频防抖防抖音频闪 + 设置「流畅画面」开关）
- **完整 USB HAL 1.3-basic（Micro-USB）**：使用 `android.hardware.usb@1.3-service.basic` 与修正的 RNDIS PID，Android 15「USB 偏好设置」文件传输（MTP）/ USB 网络共享 / MIDI / PTP 均可直接切换
- **完整 AIDL Power & Thermal HAL**：采用 `power-libperfmgr`（`powerhint.json` CPU/GPU/SchedTune 调度）与 `thermal-legacy-um`（新增 APQ8053/MSM8953 传感器表 + `case-therm-adc` PM8953 VADC 热敏修复 + 15 段 `thermal-engine.conf` 温控）
- **WiFi-only 彻底精简**：移除电话/IMS/CNE/DPM/qcrild/ATFWD/IPACM/失效 QTI perf 残留，修复 WCN3680B WiFi 配置与 3 GB RAM 内存/Dalvik 堆调优
- **核心硬件可用**：WiFi、蓝牙（AIDL BT Audio）、GNSS、OMX 视频硬解、Widevine 1.4 HAL、前后相机、35/35 传感器、扬声器（Dolby DAP 防破音调音）与内置麦克风录音修复

---

## 仓库清单（`lineage-22.2` 分支）

| 路径 | 仓库 |
|---|---|
| `device/lenovo/TB8703F` | [android_device_lenovo_TB8703F](https://github.com/autumnshiu009-ship-it/android_device_lenovo_TB8703F) |
| `device/lenovo/msm8953-common` | [android_device_lenovo_msm8953-common](https://github.com/autumnshiu009-ship-it/android_device_lenovo_msm8953-common) |
| `kernel/lenovo/msm8953` | [android_kernel_lenovo_msm8953](https://github.com/autumnshiu009-ship-it/android_kernel_lenovo_msm8953) |
| `vendor/lenovo/TB8703N` | [android_vendor_lenovo_TB8703N](https://github.com/autumnshiu009-ship-it/android_vendor_lenovo_TB8703N) |
| `vendor/lenovo/msm8953-common` | [android_vendor_lenovo_msm8953-common](https://github.com/autumnshiu009-ship-it/android_vendor_lenovo_msm8953-common) |

另有 13 个极简上游补丁（覆盖 12 个仓库）位于本仓库 [`patches/`](patches/)（涉及 `build/*`、`device/qcom/sepolicy-legacy-um`、`frameworks/base`、`frameworks/native`、`hardware/interfaces`、`hardware/qcom-caf/msm8953/audio`、`hardware/qcom-caf/thermal-legacy-um`、`hardware/qcom/wlan`、`system/libhidl`、`vendor/lineage`）。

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

### 2. 应用 13 个上游补丁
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
> **重要**：联想 P8 锁 BL 机器严禁直接刷未追加原厂 1,320 B `boot.sig` 的 `boot.img`，且禁止刷 boot 级 Magisk（实测进 900e）。请从自己的官方固件或备份中提取 `boot.sig`，配合 `scripts/p8-boot-artifacts.sh` 生成签名 boot 后，用 `scripts/p8-flash.sh` 在 TWRP 中刷入：
```bash
# 生成 boot-signed-<tag>.img（请指定你自己的 BOOT_SIG 路径）
BOOT_SIG=/path/to/boot.sig ./scripts/p8-boot-artifacts.sh <tag> out/target/product/TB8703F/P8-8703f-*.zip

# TWRP 下安全分块校验刷机（首次刷机或跨签名需追加 --wipe-data）
./scripts/p8-flash.sh rom out/target/product/TB8703F/P8-8703f-*.zip out/boot-signed-<tag>.img --reboot
```

## 致谢
- [LineageOS](https://github.com/LineageOS)
- [DeclanShao](https://github.com/DeclanShao)（TB-8703N 设备树、内核与 vendor blobs 基础）
