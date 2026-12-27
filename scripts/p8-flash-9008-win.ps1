<#
.SYNOPSIS
    联想 P8 (TB-8703F / TB-8703N) LineageOS 22.2 纯 9008 零依赖一键刷机脚本

.DESCRIPTION
    极简纯 9008 模式一步到位刷机，无需安装 QFIL / QPST / ADB / 手动进 TWRP / 手动扩容：
    1. 仅检测高通 9008 模式（未装驱动时自动一键安装随包内置的 WHQL 签名高通驱动）；
    2. 非 9008 模式直接提示并停止，绝不做多余操作；
    3. 内置原生 C# Sahara + Firehose + 稀疏镜像流式直刷引擎：
       - 下发 prog_emmc_firehose_8953_ddr.mbn
       - 读取并备份原机 GPT 到本目录（未扩容时自动从 userdata 末尾安全切分 832 MiB vendor，p1-p48 零改动）
       - 校验 boot.sig 并写入 boot、recovery(TWRP) + 硬件 SHA256 校验
       - 直刷 vendor.img、system.img（vendor 写入后按芯片自动追加对应机型的固件布局补丁：
         把 GPU ZAP 固件放到 /vendor/firmware/，APQ 机型同步移除 telephony 配置，
         效果等同卡刷包里的 move_files.sh）
       - 写入已预格式化的空白 ext4 cache 镜像（防止 Android 首次开机因 SELinux
         无权格式化 cache_block_device 而 mount_all 失败、自动重启回 TWRP）
       - 清空 misc / userdata 引导头，首次开机由系统自动格式化加密 data 分区
       - 自动重启直接进入新系统
#>

[CmdletBinding()]
param()

$ErrorActionPreference = "Stop"
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path

$BOOT_SIG_SHA256   = "2168e5a60b042f4960e6058c52756678be29d5a1f74f49d3225cba7d6baf4a8b"
$BOOT_SIG_LEN      = 1320
$VENDOR_MIN_SECTS  = [uint64]1703936   # 832 MiB
$MIN_USERDATA_SECT = [uint64]8388608   # 4.0 GiB safety floor
$CACHE_IMG_SECTS   = [uint64]524288    # 256 MiB cache (65536 x 4 KiB ext4 blocks)
$CACHE_IMG_SHA256  = "34cf61d1a0d89fb9e4f465cd6ac6adaf6ea8d0afc964630b1c072332c5668076"
$VENDOR_IMG_SHA256 = "2c2a3ee06cb094964eb4709e6f994681053250c907978fc62cf55da6363a261c"
$VENDOR_IMG_BLKS   = [uint32]212992   # 832 MiB / 4 KiB
$VENDOR_PATCH_8703F_SHA256 = "f3965a07a931449da442500c4faacfe9564bd3012f4c37ab072e5f817e6992e5"
$VENDOR_PATCH_8703N_SHA256 = "fdbe7f6742fe6ec1672f57c8129ee1f49eb32b864fca86a4159ccf5d63890eb5"

function Write-Info([string]$Msg) { Write-Host "[P8-9008] $Msg" -ForegroundColor Cyan }
function Write-Ok([string]$Msg)   { Write-Host "[P8-9008] $Msg" -ForegroundColor Green }
function Write-Warn([string]$Msg) { Write-Host "[P8-9008] 提示: $Msg" -ForegroundColor Yellow }
function Write-Err([string]$Msg)  { Write-Host "[P8-9008] 错误: $Msg" -ForegroundColor Red }

function Get-TailSha256([string]$Path, [int]$TailBytes) {
    $fs = [System.IO.File]::OpenRead($Path)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        if ($fs.Length -lt $TailBytes) { throw "文件体积过小: $Path" }
        [void]$fs.Seek(-$TailBytes, [System.IO.SeekOrigin]::End)
        $buf = New-Object byte[] $TailBytes
        $got = 0
        while ($got -lt $TailBytes) {
            $n = $fs.Read($buf, $got, $TailBytes - $got)
            if ($n -le 0) { break }
            $got += $n
        }
        $hash = $sha.ComputeHash($buf)
        return ([System.BitConverter]::ToString($hash) -replace '-', '').ToLowerInvariant()
    } finally {
        $fs.Dispose()
        $sha.Dispose()
    }
}

function Validate-SignedImg([string]$Path, [string]$Label) {
    if (-not (Test-Path -LiteralPath $Path)) { throw "缺少 $Label 镜像: $Path" }
    $fs = [System.IO.File]::OpenRead($Path)
    try {
        $hdr = New-Object byte[] 8
        [void]$fs.Read($hdr, 0, 8)
        $magic = [System.Text.Encoding]::ASCII.GetString($hdr)
        if ($magic -ne "ANDROID!") {
            throw "$Label 镜像不是有效的 ANDROID! 镜像: $(Split-Path -Leaf $Path)"
        }
    } finally {
        $fs.Dispose()
    }
    $sig = Get-TailSha256 $Path $BOOT_SIG_LEN
    if ($sig -ne $BOOT_SIG_SHA256) {
        throw "$Label 镜像末尾 1320 字节原厂 boot.sig 校验失败，拒绝刷入！"
    }
    Write-Ok "$Label 签名校验通过 ($(Split-Path -Leaf $Path))"
}

function Validate-SparseImg([string]$Path, [string]$Label, [string]$ExpectedSha256 = "", [uint32]$ExpectedTotalBlks = 0) {
    if (-not (Test-Path -LiteralPath $Path)) { throw "缺少 $Label 镜像: $Path" }
    if ($ExpectedSha256 -ne "") {
        $sha = (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($sha -ne $ExpectedSha256.ToLowerInvariant()) {
            throw "$Label 镜像 SHA256 校验失败，拒绝刷入: $sha"
        }
    }
    $fs = [System.IO.File]::OpenRead($Path)
    try {
        $hdr = New-Object byte[] 28
        if ($fs.Read($hdr, 0, 28) -lt 28) {
            throw "$Label 镜像文件过短: $(Split-Path -Leaf $Path)"
        }
        $magicHex = [System.BitConverter]::ToString($hdr, 0, 4)
        if ($magicHex -ne "3A-FF-26-ED") {
            throw "$Label 镜像魔数校验失败（非 Android 稀疏镜像）: $(Split-Path -Leaf $Path)"
        }
        if ($ExpectedTotalBlks -gt 0) {
            $fileHdrSz = [System.BitConverter]::ToUInt16($hdr, 8)
            $chunkHdrSz = [System.BitConverter]::ToUInt16($hdr, 10)
            $blkSz = [System.BitConverter]::ToUInt32($hdr, 12)
            $totalBlks = [System.BitConverter]::ToUInt32($hdr, 16)
            $totalChunks = [System.BitConverter]::ToUInt32($hdr, 20)
            if ($fileHdrSz -lt 28 -or $chunkHdrSz -lt 12 -or $blkSz -ne 4096 -or $totalBlks -ne $ExpectedTotalBlks -or $totalChunks -lt 1 -or $totalChunks -gt 4096) {
                throw "$Label 镜像容量校验失败 (blk=$blkSz, total_blks=$totalBlks, chunks=$totalChunks)，应为 $ExpectedTotalBlks 个 4 KiB 块！"
            }
        }
    } finally {
        $fs.Dispose()
    }
    $mb = [Math]::Round((Get-Item -LiteralPath $Path).Length / 1MB, 2)
    Write-Ok "$Label 镜像就绪 ($(Split-Path -Leaf $Path), ${mb} MiB)"
}

function Validate-CacheImg([string]$Path, [string]$Label) {
    if (-not (Test-Path -LiteralPath $Path)) { throw "缺少 $Label 镜像: $Path" }
    $sha = (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($sha -ne $CACHE_IMG_SHA256) {
        throw "$Label 镜像 SHA256 校验失败，拒绝刷入: $sha"
    }
    $bytes = [System.IO.File]::ReadAllBytes($Path)
    if ($bytes.Length -lt 28 -or $bytes[0] -ne 0x3A -or $bytes[1] -ne 0xFF -or $bytes[2] -ne 0x26 -or $bytes[3] -ne 0xED) {
        throw "$Label 镜像魔数校验失败（非 Android 稀疏镜像）: $(Split-Path -Leaf $Path)"
    }
    $blkSz = [System.BitConverter]::ToUInt32($bytes, 12)
    $totalBlks = [System.BitConverter]::ToUInt32($bytes, 16)
    $totalChunks = [System.BitConverter]::ToUInt32($bytes, 20)
    if ($blkSz -ne 4096 -or ([uint64]$totalBlks * [uint64]4096) -ne ($CACHE_IMG_SECTS * [uint64]512)) {
        throw "$Label 镜像容量校验失败 (blk=$blkSz, total_blks=$totalBlks)，应为 256 MiB ext4！"
    }
    if ($totalChunks -lt 1 -or $totalChunks -gt 256) {
        throw "$Label 镜像稀疏块数量异常 ($totalChunks)"
    }
    Write-Ok "$Label 空白 ext4 镜像就绪 ($(Split-Path -Leaf $Path), 256 MiB / $($bytes.Length) 字节)"
}

function Get-ActiveSerialMap {
    $map = @{}
    try {
        $props = Get-ItemProperty -Path 'HKLM:\HARDWARE\DEVICEMAP\SERIALCOMM' -ErrorAction Stop
        foreach ($p in $props.PSObject.Properties) {
            if ($p.Name -notlike 'PS*') {
                $map[$p.Name] = [string]$p.Value
            }
        }
    } catch {}
    return $map
}

function Get-9008Status {
    $comPorts = @()
    $errorPorts = @()
    $noDriver = @()
    $devs = @()

    $activePorts = @()
    try { $activePorts = @([System.IO.Ports.SerialPort]::GetPortNames()) } catch {}
    $serialMap = Get-ActiveSerialMap
    foreach ($v in $serialMap.Values) {
        if ($v -and ($activePorts -notcontains $v)) { $activePorts += $v }
    }

    try {
        $devs = @(Get-CimInstance -ClassName Win32_PnPEntity -ErrorAction Stop | Where-Object {
            ($_.DeviceID -match 'VID_05C6&PID_9008') -or ($_.Name -match 'QDLoader 9008|QHSUSB__BULK')
        })
    } catch {
        $devs = @(Get-WmiObject Win32_PnPEntity -ErrorAction SilentlyContinue | Where-Object {
            ($_.DeviceID -match 'VID_05C6&PID_9008') -or ($_.Name -match 'QDLoader 9008|QHSUSB__BULK')
        })
    }

    foreach ($d in $devs) {
        $errCode = 0
        if ($null -ne $d.ConfigManagerErrorCode) { $errCode = [int]$d.ConfigManagerErrorCode }
        $statusStr = if ($d.Status) { [string]$d.Status } else { "Unknown" }
        $svcStr = if ($d.Service) { [string]$d.Service } else { "(none)" }

        if ($d.Name -match '\(COM(\d+)\)') {
            $com = "COM$($Matches[1])"
            $inSerial = ($activePorts -contains $com)
            $obj = [PSCustomObject]@{
                ComPort      = $com
                Name         = $d.Name
                DeviceID     = $d.DeviceID
                Status       = $statusStr
                ErrorCode    = $errCode
                Service      = $svcStr
                InSerialComm = $inSerial
            }
            if ($errCode -eq 0 -and $inSerial) {
                $comPorts += $obj
            } else {
                $errorPorts += $obj
            }
        } else {
            $noDriver += [PSCustomObject]@{
                Name      = $d.Name
                DeviceID  = $d.DeviceID
                Status    = $statusStr
                ErrorCode = $errCode
                Service   = $svcStr
            }
        }
    }

    return [PSCustomObject]@{
        ComPorts    = $comPorts
        ErrorPorts  = $errorPorts
        NoDriver    = $noDriver
        ActivePorts = $activePorts
        SerialMap   = $serialMap
    }
}

function Show-9008PortDiagnostics($st) {
    foreach ($ep in $st.ErrorPorts) {
        Write-Err ("检测到 9008 设备但端口不可用: {0} ({1})" -f $ep.ComPort, $ep.Name)
        Write-Host ("  - 设备状态: Status={0}, 错误码={1}, 驱动服务={2}, SERIALCOMM注册={3}" -f $ep.Status, $ep.ErrorCode, $ep.Service, $ep.InSerialComm) -ForegroundColor Yellow
        Write-Host ("  - 设备实例: {0}" -f $ep.DeviceID) -ForegroundColor DarkGray
        switch ($ep.ErrorCode) {
            52 {
                Write-Host "  - 原因: Windows 阻止了未通过签名验证的高通 9008 驱动（错误码 52）。" -ForegroundColor Red
                Write-Host "  - 解决: 请在设备管理器卸载当前 9008 驱动后重试，或关闭 Windows「内核隔离 -> 内存完整性」/ 启用「禁用驱动程序强制签名」。" -ForegroundColor Yellow
            }
            39 {
                Write-Host "  - 原因: 高通 9008 驱动加载失败（错误码 39，Windows 11「内核隔离 / 内存完整性」经常拦截旧版 qcusbser.sys）。" -ForegroundColor Red
                Write-Host "  - 解决: 打开「Windows 安全中心 -> 设备安全性 -> 内核隔离 -> 内存完整性」暂时关闭并重启电脑，再重新刷机。" -ForegroundColor Yellow
            }
            10 {
                Write-Host "  - 原因: 9008 设备无法启动（错误码 10，常见于 9008 状态卡死或 USB 接口供电/兼容异常）。" -ForegroundColor Red
                Write-Host "  - 解决: 拔线，长按平板电源键 10 秒彻底关机，换电脑主板后置 USB 口，按住【音量上键】插线重新进 9008。" -ForegroundColor Yellow
            }
            22 {
                Write-Host "  - 原因: 该 9008 设备在设备管理器中被禁用了（错误码 22），请右键启用后重试。" -ForegroundColor Red
            }
            0 {
                Write-Host "  - 原因: 设备管理器显示正常，但 Windows 未生成串口对象 \\.\$($ep.ComPort)（常见于驱动未真正绑定为串口或端口刚断开）。" -ForegroundColor Red
                Write-Host "  - 解决: 拔线，长按电源键 10 秒彻底关机，按住【音量上键】重新插线进 9008；若仍出现请在设备管理器查看「端口 (COM 和 LPT)」中是否有黄色感叹号。" -ForegroundColor Yellow
            }
            default {
                Write-Host ("  - 原因: Windows 设备管理器报错（错误码 {0}），请打开设备管理器查看该设备属性中的具体报错。" -f $ep.ErrorCode) -ForegroundColor Red
            }
        }
    }
    $ap = if ($st.ActivePorts.Count -gt 0) { $st.ActivePorts -join ", " } else { "(无任何活动 COM 端口)" }
    Write-Host ("  - 当前系统活动串口: {0}" -f $ap) -ForegroundColor DarkGray
}

function Wait-9008Reenter([string]$Reason) {
    Write-Host ""
    Write-Warn $Reason
    Write-Host "请按以下步骤重新进入 9008 模式：" -ForegroundColor Yellow
    Write-Host "  1. 拔掉连接电脑的 USB 数据线；"
    Write-Host "  2. 长按平板电源键 10 秒彻底关机；"
    Write-Host "  3. 按住【音量上键（音量+）】不放，插上连接电脑的 USB 数据线，保持黑屏进入 9008；"
    Write-Host ""
    [void](Read-Host "确认平板已重新进入 9008 后按回车继续")
}

function Wait-9008ComPorts([int]$TimeoutSeconds = 15) {
    $st = Get-9008Status
    for ($i = 0; $i -lt $TimeoutSeconds -and $st.ComPorts.Count -eq 0; $i++) {
        Start-Sleep -Seconds 1
        $st = Get-9008Status
    }
    return $st
}

function Select-9008TargetPort($st) {
    if ($st.ComPorts.Count -eq 0) { return $null }
    if ($st.ComPorts.Count -eq 1) { return $st.ComPorts[0] }
    Write-Warn "检测到多个 9008 端口，请选择目标端口："
    for ($i = 0; $i -lt $st.ComPorts.Count; $i++) {
        Write-Host ("  [{0}] {1} - {2}" -f ($i + 1), $st.ComPorts[$i].ComPort, $st.ComPorts[$i].Name)
    }
    $sel = (Read-Host "请输入序号 (1-$($st.ComPorts.Count))").Trim()
    $idx = 0
    if (-not [int]::TryParse($sel, [ref]$idx) -or $idx -lt 1 -or $idx -gt $st.ComPorts.Count) {
        throw "无效选择。"
    }
    return $st.ComPorts[$idx - 1]
}

function Ensure-9008DriverNoSuspend([string]$ServiceName, [string]$DeviceId) {
    if ($ServiceName -notmatch '^(RWUSBSER|qcusbser)$') { return $false }
    $regPath = "HKLM:\SYSTEM\CurrentControlSet\Services\$ServiceName"
    if (-not (Test-Path -LiteralPath $regPath)) { return $false }
    $pm = $null
    $ss = $null
    try {
        $props = Get-ItemProperty -LiteralPath $regPath -ErrorAction Stop
        $pm = $props.QCDriverPowerManagementEnabled
        $ss = $props.QCDriverSelectiveSuspendIdleTime
    } catch {}
    if (($null -ne $pm -and [int]$pm -ne 0) -or ($null -ne $ss -and [int]$ss -ne 0)) {
        Write-Warn "检测到驱动 $ServiceName 开启了 2 秒 USB 自动休眠（会令联想 P8 9008 通道挂起），正在关闭驱动休眠..."
        $regEsc = $regPath.Replace("'", "''")
        $elevScript = @"
`$ErrorActionPreference = 'Stop'
Set-ItemProperty -LiteralPath '$regEsc' -Name 'QCDriverPowerManagementEnabled' -Type DWord -Value 0 -Force
Set-ItemProperty -LiteralPath '$regEsc' -Name 'QCDriverSelectiveSuspendIdleTime' -Type DWord -Value 0 -Force
exit 0
"@
        $b64 = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($elevScript))
        try {
            $proc = Start-Process -FilePath "powershell.exe" -ArgumentList @("-NoProfile", "-ExecutionPolicy", "Bypass", "-EncodedCommand", $b64) -Verb RunAs -Wait -PassThru
        } catch {
            throw "无法获取管理员权限关闭 $ServiceName USB 自动休眠：$($_.Exception.Message)。请右键以管理员身份运行「一键刷机.bat」后重试。"
        }
        if ($proc.ExitCode -ne 0) {
            throw "关闭 $ServiceName USB 自动休眠失败（退出码 $($proc.ExitCode)）。请右键以管理员身份运行「一键刷机.bat」后重试。"
        }
        Write-Ok "已关闭 $ServiceName USB 自动休眠（注册表已写入，重新插线进入 9008 后生效）"
        return $true
    }
    return $false
}

function Install-Bundled9008Driver([string]$InfPath, [string]$ProblemDeviceId = "") {
    if (-not (Test-Path -LiteralPath $InfPath)) {
        throw "未找到随包内置的微软 WHQL 签名 9008 驱动文件: $InfPath"
    }
    Write-Info "正在请求管理员权限自动安装随包内置的 2025 微软 WHQL 签名 9008 驱动（支持 Win10/Win11 安全启动与内存完整性）..."

    $infEsc = $InfPath.Replace("'", "''")
    $devEsc = $ProblemDeviceId.Replace("'", "''")
    $elevScript = @"
`$ErrorActionPreference = 'Continue'
`$inf = '$infEsc'
`$dev = '$devEsc'
& pnputil.exe /add-driver `$inf /install | Out-Null
`$rc = `$LASTEXITCODE
if (`$rc -ne 0 -and `$rc -ne 259 -and `$rc -ne 3010) { exit `$rc }
if (`$dev -and ([System.Environment]::OSVersion.Version.Build -ge 19041)) {
    Start-Sleep -Milliseconds 800
    & pnputil.exe /remove-device `$dev | Out-Null
    Start-Sleep -Milliseconds 800
    & pnputil.exe /scan-devices | Out-Null
    Start-Sleep -Milliseconds 1200
}
# 必须在 remove/scan 重新枚举之后再写注册表，避免驱动服务配置被覆盖
foreach (`$svc in @('RWUSBSER', 'qcusbser')) {
    `$rp = "HKLM:\SYSTEM\CurrentControlSet\Services\`$svc"
    if (Test-Path -LiteralPath `$rp) {
        Set-ItemProperty -LiteralPath `$rp -Name 'QCDriverPowerManagementEnabled' -Type DWord -Value 0 -Force
        Set-ItemProperty -LiteralPath `$rp -Name 'QCDriverSelectiveSuspendIdleTime' -Type DWord -Value 0 -Force
    }
}
exit 0
"@
    $b64 = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($elevScript))
    try {
        $proc = Start-Process -FilePath "powershell.exe" -ArgumentList @("-NoProfile", "-ExecutionPolicy", "Bypass", "-EncodedCommand", $b64) -Verb RunAs -Wait -PassThru
    } catch {
        throw "无法获取管理员权限安装 9008 驱动：$($_.Exception.Message)。请右键以管理员身份运行「一键刷机.bat」后重试。"
    }
    if ($proc.ExitCode -ne 0 -and $proc.ExitCode -ne 259 -and $proc.ExitCode -ne 3010) {
        throw "9008 WHQL 驱动安装失败（退出码 $($proc.ExitCode)）。"
    }
    Write-Ok "微软 WHQL 签名 9008 驱动安装完成（已关闭驱动 USB 自动休眠）"
    Wait-9008Reenter "驱动安装/替换完成后必须重新插线进入 9008：既让新驱动和休眠设置生效，也重置平板侧一次性 Sahara 状态机。"
    Write-Info "正在等待系统重新识别 9008 COM 端口..."
    return (Wait-9008ComPorts 15)
}

$P8EdlCSharpSource = @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Xml;

namespace P8Edl
{
    public sealed class GptPartitionInfo
    {
        public string Name;
        public ulong StartLba;
        public ulong LastLba;
        public ulong NumSectors;
    }

    public sealed class FirehoseResponse
    {
        public bool IsAck;
        public bool RawMode;
        public string Value;
        public Dictionary<string, string> Attributes;
        public List<string> Logs;

        public FirehoseResponse()
        {
            Attributes = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
            Logs = new List<string>();
        }
    }

    public sealed class P8EdlClient : IDisposable
    {
        // --- Win32 constants ---
        private const uint GENERIC_READ = 0x80000000u;
        private const uint GENERIC_WRITE = 0x40000000u;
        private const uint OPEN_EXISTING = 3u;
        private const uint FILE_FLAG_OVERLAPPED = 0x40000000u;
        private const uint PURGE_TXABORT = 0x0001u;
        private const uint PURGE_TXCLEAR = 0x0004u;
        private const uint MAXDWORD = 0xFFFFFFFFu;
        private const uint WAIT_OBJECT_0 = 0x00000000u;
        private const uint WAIT_TIMEOUT = 0x00000102u;
        private const int ERROR_IO_PENDING = 997;
        private const int ERROR_OPERATION_ABORTED = 995;
        private const int MaxWriteSliceBytes = 65536; // 切片写入，避免 rwusbser/USB3 下单次 1 MiB IRP 卡死

        // --- Sahara constants (from qdl/src/sahara.c & qdl.h) ---
        private const uint SAHARA_HELLO_CMD = 0x01u;
        private const uint SAHARA_HELLO_RESP_CMD = 0x02u;
        private const uint SAHARA_READ_DATA_CMD = 0x03u;
        private const uint SAHARA_END_OF_IMAGE_CMD = 0x04u;
        private const uint SAHARA_DONE_CMD = 0x05u;
        private const uint SAHARA_DONE_RESP_CMD = 0x06u;
        private const uint SAHARA_RESET_CMD = 0x07u;
        private const uint SAHARA_RESET_RESP_CMD = 0x08u;
        private const uint SAHARA_CMD_READY_CMD = 0x0Bu;
        private const uint SAHARA_SWITCH_MODE_CMD = 0x0Cu;
        private const uint SAHARA_EXECUTE_REQ_CMD = 0x0Du;
        private const uint SAHARA_EXECUTE_RSP_CMD = 0x0Eu;
        private const uint SAHARA_EXECUTE_DATA_CMD = 0x0Fu;
        private const uint SAHARA_READ_DATA64_CMD = 0x12u;

        private const uint SAHARA_VERSION = 2u;
        private const uint SAHARA_COMPATIBLE = 1u;
        private const uint SAHARA_SUCCESS = 0u;
        private const uint SAHARA_MODE_IMAGE_TX_PENDING = 0u;
        private const uint SAHARA_MODE_COMMAND = 3u;
        private const uint SAHARA_EXEC_CMD_MSM_HW_ID_READ = 0x02u;
        private const uint SAHARA_ID_EHOSTDL_IMG = 13u;

        private const uint MSM_ID_APQ8053 = 0x0660E1u; // Lenovo P8 TB-8703F (Wi-Fi)
        private const uint MSM_ID_MSM8953 = 0x0460E1u; // Lenovo P8 TB-8703N / TB-8703X (LTE)

        private const uint SAHARA_HELLO_LENGTH = 0x30u;       // 48
        private const uint SAHARA_READ_DATA_LENGTH = 0x14u;   // 20
        private const uint SAHARA_READ_DATA64_LENGTH = 0x20u; // 32
        private const uint SAHARA_END_OF_IMAGE_LENGTH = 0x10u;// 16
        private const uint SAHARA_DONE_LENGTH = 0x08u;        // 8
        private const uint SAHARA_DONE_RESP_LENGTH = 0x0Cu;   // 12
        private const uint SAHARA_RESET_LENGTH = 0x08u;       // 8
        private const uint SAHARA_CMD_READY_LENGTH = 0x08u;   // 8
        private const uint SAHARA_SWITCH_MODE_LENGTH = 0x0Cu; // 12
        private const uint SAHARA_EXECUTE_REQ_LENGTH = 0x0Cu; // 12
        private const uint SAHARA_EXECUTE_RSP_LENGTH = 0x10u; // 16
        private const uint SAHARA_EXECUTE_DATA_LENGTH = 0x0Cu;// 12

        private static readonly byte[] XML_START_BYTES = Encoding.ASCII.GetBytes("<?xml");
        private static readonly byte[] DATA_END_BYTES = Encoding.ASCII.GetBytes("</data>");

        [StructLayout(LayoutKind.Sequential)]
        private struct DCB
        {
            public uint DCBlength;
            public uint BaudRate;
            public uint Flags;
            public ushort wReserved;
            public ushort XonLim;
            public ushort XoffLim;
            public byte ByteSize;
            public byte Parity;
            public byte StopBits;
            public byte XonChar;
            public byte XoffChar;
            public byte ErrorChar;
            public byte EofChar;
            public byte EvtChar;
            public ushort wReserved1;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct COMMTIMEOUTS
        {
            public uint ReadIntervalTimeout;
            public uint ReadTotalTimeoutMultiplier;
            public uint ReadTotalTimeoutConstant;
            public uint WriteTotalTimeoutMultiplier;
            public uint WriteTotalTimeoutConstant;
        }

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern IntPtr CreateFileW(
            string lpFileName,
            uint dwDesiredAccess,
            uint dwShareMode,
            IntPtr lpSecurityAttributes,
            uint dwCreationDisposition,
            uint dwFlagsAndAttributes,
            IntPtr hTemplateFile);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool CloseHandle(IntPtr hObject);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool GetCommState(IntPtr hFile, ref DCB lpDCB);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool SetCommState(IntPtr hFile, ref DCB lpDCB);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool SetCommTimeouts(IntPtr hFile, ref COMMTIMEOUTS lpCommTimeouts);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool SetupComm(IntPtr hFile, uint dwInQueue, uint dwOutQueue);

        [StructLayout(LayoutKind.Sequential)]
        private struct COMSTAT
        {
            public uint Flags;
            public uint cbInQue;
            public uint cbOutQue;
        }

        private const uint SETRTS = 3u;
        private const uint SETDTR = 5u;

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool PurgeComm(IntPtr hFile, uint dwFlags);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool EscapeCommFunction(IntPtr hFile, uint dwFunc);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool ClearCommError(IntPtr hFile, out uint lpErrors, out COMSTAT lpStat);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool GetCommModemStatus(IntPtr hFile, out uint lpModemStat);

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern IntPtr CreateEventW(
            IntPtr lpEventAttributes,
            bool bManualReset,
            bool bInitialState,
            string lpName);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool ResetEvent(IntPtr hEvent);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool ReadFile(
            IntPtr hFile,
            IntPtr lpBuffer,
            uint nNumberOfBytesToRead,
            IntPtr lpNumberOfBytesRead,
            IntPtr lpOverlapped);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool WriteFile(
            IntPtr hFile,
            IntPtr lpBuffer,
            uint nNumberOfBytesToWrite,
            IntPtr lpNumberOfBytesWritten,
            IntPtr lpOverlapped);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern uint WaitForSingleObject(IntPtr hHandle, uint dwMilliseconds);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool CancelIoEx(IntPtr hFile, IntPtr lpOverlapped);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool GetOverlappedResult(
            IntPtr hFile,
            IntPtr lpOverlapped,
            out uint lpNumberOfBytesTransferred,
            bool bWait);

        // --- Instance state ---
        private IntPtr _hPort;
        private IntPtr _hEvent;
        private IntPtr _ovlPtr;
        private int _lastReadTimeoutMs;
        private bool _disposed;

        // Persistent stream buffer (handles split XML, concatenated XML, and XML+rawmode splicing)
        private byte[] _rxBuf;
        private int _rxHead;
        private int _rxTail;

        public int MaxPayloadSizeToTarget { get; private set; }
        public int SectorSize { get; private set; }
        public ulong DetectedHwId { get; private set; }
        public uint DetectedMsmId { get; private set; }
        public string DetectedModel { get; private set; }
        public Action<string> OnLog;
        public Action<string> OnDeviceLog;
        public Action<long, long> OnProgress;

        public P8EdlClient()
        {
            _hPort = new IntPtr(-1);
            _hEvent = IntPtr.Zero;
            _ovlPtr = IntPtr.Zero;
            _lastReadTimeoutMs = -1;
            _rxBuf = new byte[65536];
            _rxHead = 0;
            _rxTail = 0;
            MaxPayloadSizeToTarget = 262144; // 256 KiB initial request (conservative for rwusbser/QUD serial)
            SectorSize = 512;
        }

        private void Log(string msg)
        {
            Action<string> cb = OnLog;
            if (cb != null)
            {
                cb(msg);
            }
        }

        private void DeviceLog(string msg)
        {
            Action<string> cb = OnDeviceLog;
            if (cb != null)
            {
                cb(msg);
            }
        }

        public void Open(string comPort)
        {
            if (string.IsNullOrEmpty(comPort))
            {
                throw new ArgumentException("COM port cannot be empty.");
            }

            string path = comPort.Trim();
            if (!path.StartsWith("\\\\.\\", StringComparison.Ordinal))
            {
                path = "\\\\.\\" + path;
            }

            IntPtr h = CreateFileW(
                path,
                GENERIC_READ | GENERIC_WRITE,
                0u,
                IntPtr.Zero,
                OPEN_EXISTING,
                FILE_FLAG_OVERLAPPED,
                IntPtr.Zero);

            if (h == new IntPtr(-1) || h == IntPtr.Zero)
            {
                int err = Marshal.GetLastWin32Error();
                throw new IOException(string.Format("无法打开串口 {0} (Win32 错误码 {1})。请关闭 QFIL/MiFlash/其他占用端口的程序后重试。", path, err));
            }

            _hPort = h;
            try
            {
                DCB dcb = new DCB();
                dcb.DCBlength = (uint)Marshal.SizeOf(typeof(DCB));
                if (!GetCommState(_hPort, ref dcb))
                {
                    throw new IOException(string.Format("GetCommState 失败 (Win32={0})", Marshal.GetLastWin32Error()));
                }

                dcb.BaudRate = 115200u;
                dcb.ByteSize = 8;
                dcb.Parity = 0;    // NOPARITY
                dcb.StopBits = 0;  // ONESTOPBIT
                // fBinary=1 (0x0001), fDtrControl=ENABLE (0x0010), fRtsControl=ENABLE (0x1000),
                // all flow control / parity / null / abort-on-error bits = 0.
                dcb.Flags = 0x00001011u;

                if (!SetCommState(_hPort, ref dcb))
                {
                    throw new IOException(string.Format("SetCommState 失败 (Win32={0})", Marshal.GetLastWin32Error()));
                }

                SetupComm(_hPort, 65536u, 65536u);
                EscapeCommFunction(_hPort, SETDTR);
                EscapeCommFunction(_hPort, SETRTS);
                uint initErr;
                COMSTAT initStat;
                ClearCommError(_hPort, out initErr, out initStat);

                ApplyReadTimeout(1000);

                // CRITICAL (qdl/src/qud.c): Purge TX ONLY! Never purge RX, because
                // qcusbser.sys may already have buffered the device's one-shot Sahara HELLO.
                PurgeComm(_hPort, PURGE_TXCLEAR | PURGE_TXABORT);

                _hEvent = CreateEventW(IntPtr.Zero, true, false, null);
                if (_hEvent == IntPtr.Zero)
                {
                    throw new IOException(string.Format("CreateEventW 失败 (Win32={0})", Marshal.GetLastWin32Error()));
                }

                _ovlPtr = Marshal.AllocHGlobal(Marshal.SizeOf(typeof(NativeOverlapped)));
            }
            catch
            {
                Dispose();
                throw;
            }
        }

        private void ApplyReadTimeout(int timeoutMs)
        {
            int clamped = timeoutMs < 1 ? 1 : timeoutMs;
            if (clamped == _lastReadTimeoutMs)
            {
                return;
            }

            COMMTIMEOUTS to = new COMMTIMEOUTS();
            to.ReadIntervalTimeout = MAXDWORD;
            to.ReadTotalTimeoutMultiplier = MAXDWORD;
            to.ReadTotalTimeoutConstant = (uint)clamped;
            to.WriteTotalTimeoutMultiplier = 0u;
            to.WriteTotalTimeoutConstant = 0u;

            if (!SetCommTimeouts(_hPort, ref to))
            {
                throw new IOException(string.Format("SetCommTimeouts 失败 (Win32={0})", Marshal.GetLastWin32Error()));
            }
            _lastReadTimeoutMs = clamped;
        }

        private string GetPortDiag()
        {
            uint errs = 0u;
            COMSTAT st = new COMSTAT();
            uint modem = 0u;
            bool okStat = ClearCommError(_hPort, out errs, out st);
            bool okModem = GetCommModemStatus(_hPort, out modem);
            return string.Format("CommErr=0x{0:X}, Flags=0x{1:X}, InQue={2}, OutQue={3}, Modem=0x{4:X} (ok={5}/{6})",
                errs, st.Flags, st.cbInQue, st.cbOutQue, modem, okStat ? 1 : 0, okModem ? 1 : 0);
        }

        // Returns: >0 bytes transferred, 0 on timeout, throws IOException on fatal transport error
        private int OverlappedTransfer(byte[] buf, int offset, int count, int timeoutMs, bool isWrite)
        {
            if (count <= 0)
            {
                return 0;
            }

            if (!isWrite)
            {
                ApplyReadTimeout(timeoutMs);
            }

            ResetEvent(_hEvent);
            NativeOverlapped ovl = new NativeOverlapped();
            ovl.EventHandle = _hEvent;
            Marshal.StructureToPtr(ovl, _ovlPtr, false);

            GCHandle pin = GCHandle.Alloc(buf, GCHandleType.Pinned);
            try
            {
                IntPtr ptr = new IntPtr(pin.AddrOfPinnedObject().ToInt64() + offset);
                bool ok;
                if (isWrite)
                {
                    ok = WriteFile(_hPort, ptr, (uint)count, IntPtr.Zero, _ovlPtr);
                }
                else
                {
                    ok = ReadFile(_hPort, ptr, (uint)count, IntPtr.Zero, _ovlPtr);
                }

                uint transferred;
                if (ok)
                {
                    if (!GetOverlappedResult(_hPort, _ovlPtr, out transferred, false))
                    {
                        int err = Marshal.GetLastWin32Error();
                        string hint = err == 5 ? "（USB 连接已断开或供电不足，请更换主板直连 USB 口/数据线，长按电源键 10 秒后重进 9008 重试）" : "";
                        throw new IOException(string.Format("GetOverlappedResult(sync) 失败 (Win32={0}){1}", err, hint));
                    }
                    return (int)transferred;
                }

                int ioErr = Marshal.GetLastWin32Error();
                if (ioErr != ERROR_IO_PENDING)
                {
                    string hint = ioErr == 5 ? "（USB 连接已断开或端口被占用，请检查数据线并重进 9008 后重试）" : "";
                    throw new IOException(string.Format("串口 {0} 失败 (Win32={1}){2}", isWrite ? "写入" : "读取", ioErr, hint));
                }

                // Add 250ms grace over COMMTIMEOUTS for reads (matches qdl/src/qud.c:495)
                uint waitMs = (uint)(isWrite ? timeoutMs : (timeoutMs + 250));
                uint wait = WaitForSingleObject(_hEvent, waitMs);

                if (wait == WAIT_TIMEOUT)
                {
                    CancelIoEx(_hPort, _ovlPtr);
                    // MUST wait for cancellation completion before unpinning buffer!
                    bool completed = GetOverlappedResult(_hPort, _ovlPtr, out transferred, true);
                    if (completed && transferred > 0u)
                    {
                        return (int)transferred;
                    }
                    int cancelErr = Marshal.GetLastWin32Error();
                    if (!completed && cancelErr != ERROR_OPERATION_ABORTED)
                    {
                        throw new IOException(string.Format("串口取消超时 I/O 异常 (Win32={0})", cancelErr));
                    }
                    return 0; // timed out cleanly
                }

                if (wait != WAIT_OBJECT_0)
                {
                    CancelIoEx(_hPort, _ovlPtr);
                    GetOverlappedResult(_hPort, _ovlPtr, out transferred, true);
                    throw new IOException(string.Format("WaitForSingleObject 异常 (ret=0x{0:X}, Win32={1})", wait, Marshal.GetLastWin32Error()));
                }

                if (!GetOverlappedResult(_hPort, _ovlPtr, out transferred, false))
                {
                    int err = Marshal.GetLastWin32Error();
                    string hint = err == 5 ? "（USB 连接已断开或供电不足，请更换主板直连 USB 口/数据线，长按电源键 10 秒后重进 9008 重试）" : "";
                    throw new IOException(string.Format("GetOverlappedResult 失败 (Win32={0}){1}", err, hint));
                }

                return (int)transferred;
            }
            finally
            {
                pin.Free();
            }
        }

        private void WriteAll(byte[] buf, int offset, int count, int timeoutMs)
        {
            int sent = 0;
            Stopwatch sw = Stopwatch.StartNew();
            while (sent < count)
            {
                int rem = timeoutMs - (int)sw.ElapsedMilliseconds;
                if (rem <= 0)
                {
                    throw new TimeoutException(string.Format("串口写入超时 ({0}/{1} 字节) [{2}]", sent, count, GetPortDiag()));
                }
                int slice = count - sent;
                if (slice > MaxWriteSliceBytes)
                {
                    slice = MaxWriteSliceBytes;
                }
                int n = OverlappedTransfer(buf, offset + sent, slice, rem, true);
                if (n <= 0)
                {
                    throw new TimeoutException(string.Format("串口写入超时 ({0}/{1} 字节) [{2}]", sent, count, GetPortDiag()));
                }
                sent += n;
            }
        }

        // --- Stream buffer helpers ---
        private int RxAvailable
        {
            get { return _rxTail - _rxHead; }
        }

        private void CompactRxIfNeeded(int minFree)
        {
            if (_rxHead == _rxTail)
            {
                _rxHead = 0;
                _rxTail = 0;
            }
            else if (_rxBuf.Length - _rxTail < minFree)
            {
                int avail = _rxTail - _rxHead;
                if (_rxHead > 0)
                {
                    Buffer.BlockCopy(_rxBuf, _rxHead, _rxBuf, 0, avail);
                    _rxHead = 0;
                    _rxTail = avail;
                }
                if (_rxBuf.Length - _rxTail < minFree)
                {
                    int newLen = Math.Max(_rxBuf.Length * 2, _rxTail + minFree);
                    byte[] grown = new byte[newLen];
                    Buffer.BlockCopy(_rxBuf, 0, grown, 0, _rxTail);
                    _rxBuf = grown;
                }
            }
        }

        private int ReadIntoRx(int maxBytes, int timeoutMs)
        {
            CompactRxIfNeeded(maxBytes);
            int toRead = Math.Min(maxBytes, _rxBuf.Length - _rxTail);
            int n = OverlappedTransfer(_rxBuf, _rxTail, toRead, timeoutMs, false);
            if (n > 0)
            {
                _rxTail += n;
            }
            return n;
        }

        private bool ReadExactBytes(byte[] dst, int dstOffset, int count, int timeoutMs)
        {
            int got = 0;
            Stopwatch sw = Stopwatch.StartNew();

            // Drain any buffered bytes first (crucial for rawmode bytes coalesced after </data>)
            int avail = RxAvailable;
            if (avail > 0)
            {
                int take = Math.Min(avail, count);
                Buffer.BlockCopy(_rxBuf, _rxHead, dst, dstOffset, take);
                _rxHead += take;
                got += take;
                if (_rxHead == _rxTail)
                {
                    _rxHead = 0;
                    _rxTail = 0;
                }
            }

            while (got < count)
            {
                int rem = timeoutMs - (int)sw.ElapsedMilliseconds;
                if (rem <= 0)
                {
                    return false;
                }
                // Request at most (count - got) so we never over-read past rawmode payload into trailing XML ACK
                int want = Math.Min(count - got, 65536);
                int n = OverlappedTransfer(dst, dstOffset + got, want, rem, false);
                if (n > 0)
                {
                    got += n;
                }
            }
            return true;
        }

        private static int IndexOfBytes(byte[] haystack, int start, int end, byte[] needle)
        {
            int limit = end - needle.Length;
            for (int i = start; i <= limit; i++)
            {
                bool match = true;
                for (int j = 0; j < needle.Length; j++)
                {
                    if (haystack[i + j] != needle[j])
                    {
                        match = false;
                        break;
                    }
                }
                if (match)
                {
                    return i;
                }
            }
            return -1;
        }

        private bool PeekIsXmlInRx()
        {
            int p = _rxHead;
            while (p < _rxTail && (_rxBuf[p] == 0x20 || _rxBuf[p] == 0x09 || _rxBuf[p] == 0x0A || _rxBuf[p] == 0x0D || _rxBuf[p] == 0x00))
            {
                p++;
            }
            if (_rxTail - p < XML_START_BYTES.Length)
            {
                return false;
            }
            for (int i = 0; i < XML_START_BYTES.Length; i++)
            {
                if (_rxBuf[p + i] != XML_START_BYTES[i])
                {
                    return false;
                }
            }
            return true;
        }

        private static uint ReadLE32(byte[] buf, int off)
        {
            return (uint)buf[off]
                | ((uint)buf[off + 1] << 8)
                | ((uint)buf[off + 2] << 16)
                | ((uint)buf[off + 3] << 24);
        }

        private static ulong ReadLE64(byte[] buf, int off)
        {
            return (ulong)ReadLE32(buf, off) | ((ulong)ReadLE32(buf, off + 4) << 32);
        }

        private static void WriteLE32(byte[] buf, int off, uint val)
        {
            buf[off] = (byte)(val & 0xFFu);
            buf[off + 1] = (byte)((val >> 8) & 0xFFu);
            buf[off + 2] = (byte)((val >> 16) & 0xFFu);
            buf[off + 3] = (byte)((val >> 24) & 0xFFu);
        }

        // =====================================================================
        // SAHARA PROTOCOL
        // =====================================================================

        private void SendSaharaHelloResp(uint mode)
        {
            byte[] pkt = new byte[SAHARA_HELLO_LENGTH];
            WriteLE32(pkt, 0, SAHARA_HELLO_RESP_CMD);
            WriteLE32(pkt, 4, SAHARA_HELLO_LENGTH);
            WriteLE32(pkt, 8, SAHARA_VERSION);      // hardcoded 2 (matches qdl/src/sahara.c:326)
            WriteLE32(pkt, 12, SAHARA_COMPATIBLE);  // 1
            WriteLE32(pkt, 16, SAHARA_SUCCESS);     // 0
            WriteLE32(pkt, 20, mode);
            // bytes 24..47 are already 0
            WriteAll(pkt, 0, pkt.Length, 6000);
        }

        private void SendSaharaDone()
        {
            byte[] pkt = new byte[SAHARA_DONE_LENGTH];
            WriteLE32(pkt, 0, SAHARA_DONE_CMD);
            WriteLE32(pkt, 4, SAHARA_DONE_LENGTH);
            WriteAll(pkt, 0, pkt.Length, 30000);
        }

        private void SendSaharaSwitchMode(uint mode)
        {
            byte[] pkt = new byte[SAHARA_SWITCH_MODE_LENGTH];
            WriteLE32(pkt, 0, SAHARA_SWITCH_MODE_CMD);
            WriteLE32(pkt, 4, SAHARA_SWITCH_MODE_LENGTH);
            WriteLE32(pkt, 8, mode);
            WriteAll(pkt, 0, pkt.Length, 6000);
        }

        private void SendSaharaExecuteReq(uint clientCmd)
        {
            byte[] pkt = new byte[SAHARA_EXECUTE_REQ_LENGTH];
            WriteLE32(pkt, 0, SAHARA_EXECUTE_REQ_CMD);
            WriteLE32(pkt, 4, SAHARA_EXECUTE_REQ_LENGTH);
            WriteLE32(pkt, 8, clientCmd);
            WriteAll(pkt, 0, pkt.Length, 6000);
        }

        private void SendSaharaExecuteData(uint clientCmd)
        {
            byte[] pkt = new byte[SAHARA_EXECUTE_DATA_LENGTH];
            WriteLE32(pkt, 0, SAHARA_EXECUTE_DATA_CMD);
            WriteLE32(pkt, 4, SAHARA_EXECUTE_DATA_LENGTH);
            WriteLE32(pkt, 8, clientCmd);
            WriteAll(pkt, 0, pkt.Length, 6000);
        }

        private void SendSaharaReset()
        {
            byte[] pkt = new byte[SAHARA_RESET_LENGTH];
            WriteLE32(pkt, 0, SAHARA_RESET_CMD);
            WriteLE32(pkt, 4, SAHARA_RESET_LENGTH);
            try
            {
                WriteAll(pkt, 0, pkt.Length, 3000);
            }
            catch
            {
                // best-effort
            }
        }

        private static string SaharaStatusMessage(uint status)
        {
            switch (status)
            {
                case 0x00u: return "success";
                case 0x01u: return "invalid command received in current state";
                case 0x02u: return "protocol mismatch";
                case 0x03u: return "invalid target protocol version";
                case 0x04u: return "invalid host protocol version";
                case 0x05u: return "invalid packet size";
                case 0x06u: return "unexpected image ID";
                case 0x0Cu: return "general transmission/reception error";
                case 0x16u: return "timeout while receiving data";
                case 0x17u: return "timeout while transmitting data";
                case 0x18u: return "invalid host mode";
                case 0x1Cu: return "invalid mode switch";
                case 0x1Du: return "command execution failure";
                case 0x1Eu: return "invalid command execution parameter";
                case 0x1Fu: return "unsupported client command";
                case 0x20u: return "invalid client command for data response";
                case 0x21u: return "failed to authenticate hash table";
                case 0x22u: return "failed to verify ELF segment hash";
                case 0x23u: return "failed to find hash table in ELF";
                default: return string.Format("Sahara error 0x{0:X2}", status);
            }
        }

        // Reads one complete Sahara packet, or detects Firehose XML on first packet.
        // Returns: 1 = packet read into pktOut, 0 = timeout, 2 = Firehose XML detected in _rxBuf
        private int ReadSaharaPacket(int timeoutMs, bool allowFirehoseDetect, out byte[] pktOut)
        {
            pktOut = null;
            Stopwatch sw = Stopwatch.StartNew();

            while (RxAvailable < 8)
            {
                if (allowFirehoseDetect && PeekIsXmlInRx())
                {
                    return 2;
                }
                int rem = timeoutMs - (int)sw.ElapsedMilliseconds;
                if (rem <= 0)
                {
                    return 0;
                }
                int n = ReadIntoRx(4096, Math.Min(rem, 250));
                if (n > 0 && allowFirehoseDetect && PeekIsXmlInRx())
                {
                    return 2;
                }
            }

            if (allowFirehoseDetect && PeekIsXmlInRx())
            {
                return 2;
            }

            uint len = ReadLE32(_rxBuf, _rxHead + 4);
            if (len < 8u || len > 4096u)
            {
                throw new InvalidDataException(string.Format("收到非法 Sahara 包长度: {0} (cmd=0x{1:X})", len, ReadLE32(_rxBuf, _rxHead)));
            }

            pktOut = new byte[len];
            int remAll = Math.Max(1000, timeoutMs - (int)sw.ElapsedMilliseconds);
            if (!ReadExactBytes(pktOut, 0, (int)len, remAll))
            {
                return 0;
            }
            return 1;
        }

        // Uploads prog_emmc_firehose_8953_ddr.mbn via Sahara, or detects Firehose is already running.
        // Returns true if programmer was uploaded, false if Firehose was already active.
        public bool EnsureFirehose(byte[] programmerBytes)
        {
            return EnsureFirehose(programmerBytes, null);
        }

        // Supports dual Firehose programmers (TB-8703F APQ8053 000660E1 & TB-8703N MSM8953 000460E1)
        // by probing MSM_HW_ID in Sahara Command Mode before switching back to Image Transfer.
        public bool EnsureFirehose(byte[] programmer8703fBytes, byte[] programmer8703nBytes)
        {
            if (programmer8703fBytes == null || programmer8703fBytes.Length == 0)
            {
                throw new ArgumentException("Firehose 引导文件为空。");
            }

            byte[] activeProg = programmer8703fBytes;
            string activeProgLabel = "TB-8703F (APQ8053 / 000660E1)";
            bool canProbeHwId = (programmer8703nBytes != null && programmer8703nBytes.Length > 0);
            bool hwIdProbed = false;
            bool hwIdQueried = false;
            int cmdReadyCount = 0;

            string stage = "等待初始 HELLO";
            bool firstPacket = true;
            bool probedHello = false;
            bool uploadedAny = false;
            long totalSent = 0;
            int readChunks = 0;
            ulong lastReadOff = 0;
            ulong lastReadLen = 0;

            DetectedHwId = 0ul;
            DetectedMsmId = 0u;
            DetectedModel = "";

            while (true)
            {
                int timeout = firstPacket ? (probedHello ? 2000 : 1500) : 30000;
                byte[] pkt;
                int state = ReadSaharaPacket(timeout, firstPacket, out pkt);

                if (state == 2)
                {
                    Log("检测到设备已在 Firehose 模式，跳过 Sahara 引导下发。");
                    // Drain any remaining Firehose logs/NAK produced by an unsolicited probe
                    DrainFirehoseQuiet(300);
                    return false;
                }

                if (state == 0)
                {
                    if (firstPacket && !probedHello)
                    {
                        // Matches qdl/src/sahara.c:1443-1454:
                        // qcusbser.sys often eats the one-shot HELLO; send unsolicited HELLO_RESP first!
                        // (NEVER send <nop/> before HELLO_RESP or Sahara PBL will enter error state.)
                        Log("未收到主动 HELLO（驱动可能已缓冲或设备已在 Firehose），发送主动 Sahara 探测...");
                        SendSaharaHelloResp(canProbeHwId ? SAHARA_MODE_COMMAND : SAHARA_MODE_IMAGE_TX_PENDING);
                        stage = canProbeHwId ? "主动探测后等待 CMD_READY" : "主动探测后等待 READ_DATA";
                        probedHello = true;
                        continue;
                    }

                    if (firstPacket && probedHello)
                    {
                        // Never send Firehose XML while the target may still be in Sahara:
                        // binary/XML mismatch can wedge the one-shot PBL state machine.
                        // If the device was really in Firehose, its XML response to the
                        // HELLO_RESP probe is already detected by ReadSaharaPacket() above.
                        throw new TimeoutException(string.Format(
                            "9008 握手超时：发送 Sahara 探测后 2 秒内未收到任何响应。为避免向可能仍处于 Sahara 状态的平板误发 Firehose 指令，已安全停止。请长按电源键 10 秒彻底关机，再按住音量上键插线重新进入 9008 后重试！[{0}]",
                            GetPortDiag()));
                    }

                    string detail;
                    if (readChunks == 0)
                    {
                        detail = string.Format(
                            "阶段={0}，已传 0 块/0 字节（多为旧驱动缓存残余 HELLO、USB 休眠或端口接触异常）",
                            stage);
                    }
                    else if (totalSent < 16384)
                    {
                        detail = string.Format(
                            "阶段={0}，已传 {1} 块/{2} 字节 (最后请求 offset=0x{3:X}, len=0x{4:X}；常见于 PBL 验签拒绝或引导 HW_ID 与机型不匹配)",
                            stage, readChunks, totalSent, lastReadOff, lastReadLen);
                    }
                    else
                    {
                        detail = string.Format(
                            "阶段={0}，已传 {1} 块/{2} 字节 (最后请求 offset=0x{3:X}, len=0x{4:X}；USB 传输中断)",
                            stage, readChunks, totalSent, lastReadOff, lastReadLen);
                    }

                    string chipInfo = DetectedHwId != 0ul
                        ? string.Format("HW_ID=0x{0:X16}, 引导={1}", DetectedHwId, activeProgLabel)
                        : string.Format("引导={0}", activeProgLabel);

                    throw new TimeoutException(string.Format(
                        "Sahara 传输过程中读取超时：{0} [{1}; {2}]。请长按电源键 10 秒重新进入 9008 后重试。",
                        detail, chipInfo, GetPortDiag()));
                }

                firstPacket = false;
                uint cmd = ReadLE32(pkt, 0);
                uint len = ReadLE32(pkt, 4);

                switch (cmd)
                {
                    case SAHARA_HELLO_CMD:
                    {
                        if (len != SAHARA_HELLO_LENGTH)
                        {
                            SendSaharaReset();
                            throw new InvalidDataException(string.Format("HELLO 包长度异常: {0}", len));
                        }
                        uint ver = ReadLE32(pkt, 8);
                        uint mode = ReadLE32(pkt, 20);
                        if (canProbeHwId && !hwIdProbed && (mode == SAHARA_MODE_IMAGE_TX_PENDING || mode == SAHARA_MODE_COMMAND))
                        {
                            Log(string.Format("Sahara HELLO 收到 (version={0}, mode={1})，进入命令模式自动识别 8703F / 8703N / 8703X...", ver, mode));
                            hwIdProbed = true;
                            stage = "等待 CMD_READY";
                            SendSaharaHelloResp(SAHARA_MODE_COMMAND);
                        }
                        else
                        {
                            uint respMode = (mode == SAHARA_MODE_COMMAND) ? SAHARA_MODE_IMAGE_TX_PENDING : mode;
                            Log(string.Format("Sahara HELLO 收到 (version={0}, mode={1})，回复 HELLO_RESP (mode={2}, 引导={3})...",
                                ver, mode, respMode, activeProgLabel));
                            stage = "已回复 HELLO_RESP，等待 READ_DATA";
                            SendSaharaHelloResp(respMode);
                        }
                        break;
                    }

                    case SAHARA_CMD_READY_CMD:
                    {
                        if (len != SAHARA_CMD_READY_LENGTH)
                        {
                            SendSaharaReset();
                            throw new InvalidDataException(string.Format("CMD_READY 包长度异常: {0}", len));
                        }
                        hwIdProbed = true;
                        cmdReadyCount++;
                        if (cmdReadyCount > 2)
                        {
                            SendSaharaReset();
                            throw new IOException("Sahara 命令模式切换循环异常，请重新进入 9008 后重试。");
                        }
                        if (!hwIdQueried)
                        {
                            stage = "查询芯片 MSM_HW_ID";
                            SendSaharaExecuteReq(SAHARA_EXEC_CMD_MSM_HW_ID_READ);
                        }
                        else
                        {
                            stage = "切换回引导传输模式";
                            SendSaharaSwitchMode(SAHARA_MODE_IMAGE_TX_PENDING);
                        }
                        break;
                    }

                    case SAHARA_EXECUTE_RSP_CMD:
                    {
                        if (len != SAHARA_EXECUTE_RSP_LENGTH)
                        {
                            SendSaharaReset();
                            throw new InvalidDataException(string.Format("EXECUTE_RSP 包长度异常: {0}", len));
                        }
                        uint clientCmd = ReadLE32(pkt, 8);
                        uint dataLen = ReadLE32(pkt, 12);
                        hwIdQueried = true;

                        if (clientCmd == SAHARA_EXEC_CMD_MSM_HW_ID_READ && dataLen >= 8u && dataLen <= 1024u)
                        {
                            stage = "读取 MSM_HW_ID 数据";
                            SendSaharaExecuteData(SAHARA_EXEC_CMD_MSM_HW_ID_READ);
                            byte[] hwBuf = new byte[dataLen];
                            if (!ReadExactBytes(hwBuf, 0, (int)dataLen, 5000))
                            {
                                throw new TimeoutException(string.Format(
                                    "Sahara 读取 MSM_HW_ID ({0} 字节) 超时 [{1}]。", dataLen, GetPortDiag()));
                            }
                            ulong hwid = ReadLE64(hwBuf, 0);
                            uint msmId = (uint)((hwid >> 32) & 0x00FFFFFFu);
                            DetectedHwId = hwid;
                            DetectedMsmId = msmId;

                            if (msmId == MSM_ID_MSM8953)
                            {
                                DetectedModel = "TB-8703N / TB-8703X (MSM8953 LTE版)";
                                activeProg = programmer8703nBytes;
                                activeProgLabel = "TB-8703N/8703X (MSM8953 / 000460E1)";
                            }
                            else if (msmId == MSM_ID_APQ8053)
                            {
                                DetectedModel = "TB-8703F (APQ8053 Wi-Fi版)";
                                activeProg = programmer8703fBytes;
                                activeProgLabel = "TB-8703F (APQ8053 / 000660E1)";
                            }
                            else
                            {
                                DetectedModel = string.Format("未知芯片 (MSM_ID=0x{0:X6})", msmId);
                                activeProg = programmer8703fBytes;
                                activeProgLabel = "默认 TB-8703F (APQ8053 / 000660E1)";
                            }

                            Log(string.Format("识别到芯片 HW_ID=0x{0:X16} -> {1}，自动选用引导: {2}",
                                hwid, DetectedModel, activeProgLabel));
                        }
                        else
                        {
                            Log(string.Format("Sahara EXECUTE_RSP 异常 (cmd=0x{0:X}, len={1})，回退使用默认引导: {2}",
                                clientCmd, dataLen, activeProgLabel));
                        }

                        stage = "已发送 SWITCH_MODE，等待进入引导传输";
                        SendSaharaSwitchMode(SAHARA_MODE_IMAGE_TX_PENDING);
                        break;
                    }

                    case SAHARA_READ_DATA_CMD:
                    {
                        if (len != SAHARA_READ_DATA_LENGTH)
                        {
                            SendSaharaReset();
                            throw new InvalidDataException(string.Format("READ_DATA 包长度异常: {0}", len));
                        }
                        uint imgId = ReadLE32(pkt, 8);
                        uint offset = ReadLE32(pkt, 12);
                        uint dataLen = ReadLE32(pkt, 16);
                        HandleSaharaReadData(activeProg, activeProgLabel, imgId, offset, dataLen, ref totalSent, ref readChunks, ref lastReadOff, ref lastReadLen);
                        stage = "引导数据传输中";
                        uploadedAny = true;
                        break;
                    }

                    case SAHARA_READ_DATA64_CMD:
                    {
                        if (len != SAHARA_READ_DATA64_LENGTH)
                        {
                            SendSaharaReset();
                            throw new InvalidDataException(string.Format("READ_DATA64 包长度异常: {0}", len));
                        }
                        ulong imgId = ReadLE64(pkt, 8);
                        ulong offset = ReadLE64(pkt, 16);
                        ulong dataLen = ReadLE64(pkt, 24);
                        HandleSaharaReadData(activeProg, activeProgLabel, imgId, offset, dataLen, ref totalSent, ref readChunks, ref lastReadOff, ref lastReadLen);
                        stage = "引导数据传输中 (64-bit)";
                        uploadedAny = true;
                        break;
                    }

                    case SAHARA_END_OF_IMAGE_CMD:
                    {
                        if (len != SAHARA_END_OF_IMAGE_LENGTH)
                        {
                            SendSaharaReset();
                            throw new InvalidDataException(string.Format("END_OF_IMAGE 包长度异常: {0}", len));
                        }
                        uint imgId = ReadLE32(pkt, 8);
                        uint status = ReadLE32(pkt, 12);
                        if (status != SAHARA_SUCCESS)
                        {
                            throw new IOException(string.Format(
                                "Sahara 镜像校验/接收失败 (image={0}, status=0x{1:X2}: {2}, 已传 {3} 块/{4} 字节, 引导={5})",
                                imgId, status, SaharaStatusMessage(status), readChunks, totalSent, activeProgLabel));
                        }
                        Log(string.Format("Sahara 引导下发完毕 ({0} 块, {1} 字节, {2})，发送 DONE...",
                            readChunks, totalSent, activeProgLabel));
                        stage = "已发送 DONE，等待 DONE_RESP";
                        SendSaharaDone();
                        break;
                    }

                    case SAHARA_DONE_RESP_CMD:
                    {
                        if (len != SAHARA_DONE_RESP_LENGTH)
                        {
                            SendSaharaReset();
                            throw new InvalidDataException(string.Format("DONE_RESP 包长度异常: {0}", len));
                        }
                        uint status = ReadLE32(pkt, 8);
                        // MSM8953 / MSM8916 quirk (qdl/src/sahara.c:926-944):
                        // DONE_RESP returns status=0 (pending) even for single programmer id=13; treat as complete!
                        Log(string.Format("Sahara DONE_RESP 收到 (status={0})，Firehose 引导启动中...", status));
                        Thread.Sleep(500);
                        return uploadedAny;
                    }

                    default:
                        SendSaharaReset();
                        throw new InvalidDataException(string.Format(
                            "收到未预期的 Sahara 命令 0x{0:X} (len={1}, 阶段={2}, 已传 {3} 块/{4} 字节)",
                            cmd, len, stage, readChunks, totalSent));
                }
            }
        }

        private void HandleSaharaReadData(
            byte[] programmerBytes,
            string progLabel,
            ulong imgId,
            ulong offset,
            ulong dataLen,
            ref long totalSent,
            ref int readChunks,
            ref ulong lastReadOff,
            ref ulong lastReadLen)
        {
            if (imgId != SAHARA_ID_EHOSTDL_IMG)
            {
                SendSaharaReset();
                throw new InvalidDataException(string.Format("设备请求了未知 Sahara 镜像 ID {0}（预期 {1}）。", imgId, SAHARA_ID_EHOSTDL_IMG));
            }
            if (offset > (ulong)programmerBytes.Length || dataLen > (ulong)programmerBytes.Length - offset)
            {
                SendSaharaReset();
                throw new InvalidDataException(string.Format("Sahara 请求越界: offset=0x{0:X}, len=0x{1:X}, fileLen=0x{2:X}", offset, dataLen, programmerBytes.Length));
            }
            if (readChunks == 0)
            {
                Log(string.Format("Sahara 开始下发引导 ({0}, 首批 offset=0x{1:X}, len=0x{2:X})...", progLabel, offset, dataLen));
            }
            WriteAll(programmerBytes, (int)offset, (int)dataLen, 30000);
            totalSent += (long)dataLen;
            readChunks++;
            lastReadOff = offset;
            lastReadLen = dataLen;
        }

        // =====================================================================
        // FIREHOSE XML PROTOCOL
        // =====================================================================

        private void SendFirehoseXml(string xml)
        {
            byte[] bytes = Encoding.UTF8.GetBytes(xml);
            for (int attempt = 0; attempt < 3; attempt++)
            {
                try
                {
                    WriteAll(bytes, 0, bytes.Length, 3000);
                    return;
                }
                catch (TimeoutException)
                {
                    // Matches qdl/src/firehose.c:470-473: drain unread logs if device TX FIFO blocks writes
                    if (attempt == 2)
                    {
                        throw;
                    }
                    DrainFirehoseQuiet(200);
                }
            }
        }

        private void DrainFirehoseQuiet(int timeoutMs)
        {
            Stopwatch sw = Stopwatch.StartNew();
            while (sw.ElapsedMilliseconds < timeoutMs)
            {
                int rem = Math.Max(20, timeoutMs - (int)sw.ElapsedMilliseconds);
                int n = ReadIntoRx(4096, Math.Min(rem, 100));
                ConsumeAllCompleteXmlInRx(null, null);
                if (n == 0)
                {
                    break;
                }
            }
        }

        // Extracts complete <?xml ... </data> documents from _rxBuf.
        // Stops IMMEDIATELY if a <response ... rawmode="true"/> is parsed!
        private bool ConsumeAllCompleteXmlInRx(FirehoseResponse result, List<string> collectedLogs)
        {
            while (RxAvailable > 0)
            {
                int xmlStart = IndexOfBytes(_rxBuf, _rxHead, _rxTail, XML_START_BYTES);
                if (xmlStart < 0)
                {
                    // Keep at most last 4 bytes in case "<?xml" was split across ReadFile boundary
                    if (RxAvailable > 4)
                    {
                        _rxHead = _rxTail - 4;
                    }
                    return false;
                }

                if (xmlStart > _rxHead)
                {
                    _rxHead = xmlStart;
                }

                int endTag = IndexOfBytes(_rxBuf, _rxHead, _rxTail, DATA_END_BYTES);
                if (endTag < 0)
                {
                    // Incomplete XML packet; need more bytes from COM port
                    return false;
                }

                int xmlEnd = endTag + DATA_END_BYTES.Length;
                string xmlDocText = Encoding.UTF8.GetString(_rxBuf, _rxHead, xmlEnd - _rxHead);
                _rxHead = xmlEnd;
                if (_rxHead == _rxTail)
                {
                    _rxHead = 0;
                    _rxTail = 0;
                }

                bool enteredRawMode = ParseFirehoseXmlDocument(xmlDocText, result, collectedLogs);
                if (enteredRawMode)
                {
                    // CRITICAL: Stop immediately! Next byte at _rxBuf[_rxHead] may already be rawmode binary data!
                    return true;
                }
            }
            return false;
        }

        private bool ParseFirehoseXmlDocument(string xmlText, FirehoseResponse result, List<string> collectedLogs)
        {
            try
            {
                XmlDocument doc = new XmlDocument();
                doc.XmlResolver = null;
                doc.LoadXml(xmlText);
                XmlElement root = doc.DocumentElement;
                if (root == null)
                {
                    return false;
                }

                bool rawModeTriggered = false;
                foreach (XmlNode child in root.ChildNodes)
                {
                    if (child.NodeType != XmlNodeType.Element)
                    {
                        continue;
                    }
                    string tag = child.Name;
                    if (string.Equals(tag, "log", StringComparison.OrdinalIgnoreCase))
                    {
                        string val = (child.Attributes != null && child.Attributes["value"] != null)
                            ? child.Attributes["value"].Value
                            : "";
                        if (collectedLogs != null)
                        {
                            collectedLogs.Add(val);
                        }
                        if (result != null)
                        {
                            result.Logs.Add(val);
                        }
                        DeviceLog(val);
                    }
                    else if (string.Equals(tag, "response", StringComparison.OrdinalIgnoreCase))
                    {
                        if (result != null)
                        {
                            result.Attributes.Clear();
                            if (child.Attributes != null)
                            {
                                foreach (XmlAttribute attr in child.Attributes)
                                {
                                    result.Attributes[attr.Name] = attr.Value;
                                }
                            }
                            string val;
                            result.Attributes.TryGetValue("value", out val);
                            result.Value = val ?? "";
                            result.IsAck = string.Equals(result.Value, "ACK", StringComparison.OrdinalIgnoreCase);

                            string rm;
                            if (result.Attributes.TryGetValue("rawmode", out rm) &&
                                string.Equals(rm, "true", StringComparison.OrdinalIgnoreCase))
                            {
                                result.RawMode = true;
                                rawModeTriggered = true;
                            }
                            else
                            {
                                result.RawMode = false;
                            }
                        }
                    }
                }
                return rawModeTriggered;
            }
            catch (XmlException)
            {
                // Fallback for programmers emitting unescaped '&' or '<' inside <log value="..." />
                return ParseFirehoseXmlFallback(xmlText, result, collectedLogs);
            }
        }

        private bool ParseFirehoseXmlFallback(string xmlText, FirehoseResponse result, List<string> collectedLogs)
        {
            Match logMatch = Regex.Match(xmlText, "<log\\s+[^>]*value=\"([^\"]*)\"", RegexOptions.IgnoreCase);
            if (logMatch.Success)
            {
                string val = logMatch.Groups[1].Value;
                if (collectedLogs != null) { collectedLogs.Add(val); }
                if (result != null) { result.Logs.Add(val); }
                DeviceLog(val);
            }

            Match respMatch = Regex.Match(xmlText, "<response\\s+([^>]*)/?>", RegexOptions.IgnoreCase);
            if (respMatch.Success && result != null)
            {
                result.Attributes.Clear();
                MatchCollection attrs = Regex.Matches(respMatch.Groups[1].Value, "([A-Za-z0-9_]+)\\s*=\\s*\"([^\"]*)\"");
                foreach (Match am in attrs)
                {
                    result.Attributes[am.Groups[1].Value] = am.Groups[2].Value;
                }
                string val;
                result.Attributes.TryGetValue("value", out val);
                result.Value = val ?? "";
                result.IsAck = string.Equals(result.Value, "ACK", StringComparison.OrdinalIgnoreCase);
                string rm;
                if (result.Attributes.TryGetValue("rawmode", out rm) &&
                    string.Equals(rm, "true", StringComparison.OrdinalIgnoreCase))
                {
                    result.RawMode = true;
                    return true;
                }
            }
            return false;
        }

        private FirehoseResponse TryReadFirehoseResponse(int timeoutMs)
        {
            FirehoseResponse resp = new FirehoseResponse();
            List<string> logs = new List<string>();
            Stopwatch sw = Stopwatch.StartNew();

            while (true)
            {
                bool enteredRaw = ConsumeAllCompleteXmlInRx(resp, logs);
                if (enteredRaw)
                {
                    return resp;
                }

                bool haveResponse = !string.IsNullOrEmpty(resp.Value);
                int readTimeout = haveResponse ? 60 : Math.Min(100, Math.Max(10, timeoutMs - (int)sw.ElapsedMilliseconds));
                int n = ReadIntoRx(4096, readTimeout);

                if (n > 0)
                {
                    continue;
                }

                // Timeout on this read tick
                if (haveResponse)
                {
                    // Trailing logs drained cleanly (matches qdl/src/firehose.c:317)
                    return resp;
                }

                if (sw.ElapsedMilliseconds >= timeoutMs)
                {
                    return null;
                }
            }
        }

        private FirehoseResponse ReadFirehoseResponse(int timeoutMs, string context)
        {
            FirehoseResponse resp = TryReadFirehoseResponse(timeoutMs);
            if (resp == null)
            {
                throw new TimeoutException(string.Format("等待 Firehose 响应超时 ({0}, {1}ms)", context, timeoutMs));
            }
            return resp;
        }

        private FirehoseResponse SendConfigureOnce(int payloadSize, int timeoutMs)
        {
            string xml = string.Format(
                CultureInfo.InvariantCulture,
                "<?xml version=\"1.0\" encoding=\"UTF-8\" ?><data><configure MemoryName=\"emmc\" MaxPayloadSizeToTargetInBytes=\"{0}\" Verbose=\"0\" ZlpAwareHost=\"1\" SkipStorageInit=\"0\" /></data>",
                payloadSize);
            SendFirehoseXml(xml);
            return TryReadFirehoseResponse(timeoutMs);
        }

        public void ConfigureEmmc()
        {
            int requested = MaxPayloadSizeToTarget;
            FirehoseResponse resp = null;
            Stopwatch sw = Stopwatch.StartNew();

            // Retry up to 10s while programmer finishes booting (matches qdl/src/firehose.c:1787-1815)
            while (sw.ElapsedMilliseconds < 10000)
            {
                resp = SendConfigureOnce(requested, 500);
                if (resp != null)
                {
                    break;
                }
                Thread.Sleep(200);
            }

            if (resp == null)
            {
                throw new TimeoutException("Firehose <configure> 无响应（10秒超时）。请重新进入 9008 再试。");
            }

            int negotiated = requested;
            string sVal;
            if (!resp.IsAck)
            {
                // Target NAK'd payload size and proposed its max in MaxPayloadSizeToTargetInBytes
                int proposed;
                if (resp.Attributes.TryGetValue("MaxPayloadSizeToTargetInBytes", out sVal) &&
                    int.TryParse(sVal, NumberStyles.Integer, CultureInfo.InvariantCulture, out proposed) &&
                    proposed >= SectorSize)
                {
                    negotiated = Math.Min(proposed, 262144);
                    negotiated = (negotiated / SectorSize) * SectorSize;
                }
                else
                {
                    throw new IOException(string.Format("Firehose <configure> 被拒绝 (NAK): {0}", string.Join(" | ", resp.Logs.ToArray())));
                }
            }
            else
            {
                // ACK: honor MaxPayloadSizeToTargetInBytesSupported if provided (capped at 256 KiB)
                int supported;
                if (resp.Attributes.TryGetValue("MaxPayloadSizeToTargetInBytesSupported", out sVal) &&
                    int.TryParse(sVal, NumberStyles.Integer, CultureInfo.InvariantCulture, out supported) &&
                    supported >= SectorSize)
                {
                    negotiated = Math.Min(supported, 262144);
                    negotiated = (negotiated / SectorSize) * SectorSize;
                }
                else if (resp.Attributes.TryGetValue("MaxPayloadSizeToTargetInBytes", out sVal) &&
                         int.TryParse(sVal, NumberStyles.Integer, CultureInfo.InvariantCulture, out supported) &&
                         supported >= SectorSize)
                {
                    negotiated = Math.Min(supported, 262144);
                    negotiated = (negotiated / SectorSize) * SectorSize;
                }
            }

            if (!resp.IsAck || negotiated != requested)
            {
                Log(string.Format("重新协商 Firehose 分块大小: {0} -> {1} 字节...", requested, negotiated));
                FirehoseResponse resp2 = SendConfigureOnce(negotiated, 5000);
                if (resp2 == null || !resp2.IsAck)
                {
                    string reason = resp2 != null ? string.Join(" | ", resp2.Logs.ToArray()) : "超时";
                    throw new IOException(string.Format("Firehose 二次 <configure> ({0}B) 失败: {1}", negotiated, reason));
                }
            }

            MaxPayloadSizeToTarget = negotiated;
            Log(string.Format("Firehose eMMC 配置成功 (MaxPayloadSize={0} 字节, SectorSize={1} 字节)", MaxPayloadSizeToTarget, SectorSize));
        }

        public byte[] ReadSectors(int physicalPartition, ulong startSector, uint numSectors, int sectorSize)
        {
            string xml = string.Format(
                CultureInfo.InvariantCulture,
                "<?xml version=\"1.0\" encoding=\"UTF-8\" ?><data><read SECTOR_SIZE_IN_BYTES=\"{0}\" num_partition_sectors=\"{1}\" physical_partition_number=\"{2}\" start_sector=\"{3}\" /></data>",
                sectorSize, numSectors, physicalPartition, startSector);

            SendFirehoseXml(xml);
            FirehoseResponse startResp = ReadFirehoseResponse(10000, "read-setup");
            if (!startResp.IsAck || !startResp.RawMode)
            {
                throw new IOException(string.Format("Firehose <read> 未进入 rawmode (value={0}, rawmode={1}): {2}",
                    startResp.Value, startResp.RawMode, string.Join(" | ", startResp.Logs.ToArray())));
            }

            int totalBytes = checked((int)(numSectors * (uint)sectorSize));
            byte[] data = new byte[totalBytes];
            if (!ReadExactBytes(data, 0, totalBytes, 30000))
            {
                throw new TimeoutException(string.Format("Firehose <read> 原始扇区读取超时 (期望 {0} 字节)", totalBytes));
            }

            FirehoseResponse endResp = ReadFirehoseResponse(10000, "read-finish");
            if (!endResp.IsAck)
            {
                throw new IOException(string.Format("Firehose <read> 结束校验失败 (value={0}): {1}",
                    endResp.Value, string.Join(" | ", endResp.Logs.ToArray())));
            }

            return data;
        }

        public GptPartitionInfo FindGptPartition(string partitionName)
        {
            byte[] gpt = ReadSectors(0, 0ul, 34u, SectorSize);
            if (gpt.Length < 1024)
            {
                throw new InvalidDataException("读取到的 GPT 数据不足 1024 字节。");
            }

            string sig = Encoding.ASCII.GetString(gpt, 512, 8);
            if (!string.Equals(sig, "EFI PART", StringComparison.Ordinal))
            {
                throw new InvalidDataException(string.Format("LBA 1 未发现有效 EFI PART 签名 (实际: '{0}')，拒绝写入。", sig));
            }

            ulong entryLba = ReadLE64(gpt, 512 + 72);
            uint numEntries = ReadLE32(gpt, 512 + 80);
            uint entrySize = ReadLE32(gpt, 512 + 84);

            if (entrySize < 128u || entrySize > 512u || numEntries == 0u || numEntries > 1024u)
            {
                throw new InvalidDataException(string.Format("GPT 分区表头参数异常 (num={0}, size={1})。", numEntries, entrySize));
            }

            byte[] entryBuf = gpt;
            int entryBase;
            ulong tableBytes = (ulong)numEntries * (ulong)entrySize;
            ulong tableSectors = (tableBytes + (ulong)SectorSize - 1ul) / (ulong)SectorSize;

            if (entryLba + tableSectors <= 34ul)
            {
                entryBase = (int)(entryLba * (ulong)SectorSize);
            }
            else
            {
                entryBuf = ReadSectors(0, entryLba, (uint)tableSectors, SectorSize);
                entryBase = 0;
            }

            for (uint i = 0; i < numEntries; i++)
            {
                int off = entryBase + (int)(i * entrySize);
                if (off + 128 > entryBuf.Length)
                {
                    break;
                }

                // Skip unused entry (all-zero Type GUID, matches qdl/src/gpt.c:205)
                bool zeroGuid = true;
                for (int b = 0; b < 16; b++)
                {
                    if (entryBuf[off + b] != 0)
                    {
                        zeroGuid = false;
                        break;
                    }
                }
                if (zeroGuid)
                {
                    continue;
                }

                ulong firstLba = ReadLE64(entryBuf, off + 32);
                ulong lastLba = ReadLE64(entryBuf, off + 40);
                if (lastLba < firstLba)
                {
                    continue;
                }

                string rawName = Encoding.Unicode.GetString(entryBuf, off + 56, 72);
                int nul = rawName.IndexOf('\0');
                string name = nul >= 0 ? rawName.Substring(0, nul) : rawName;

                if (string.Equals(name, partitionName, StringComparison.Ordinal))
                {
                    GptPartitionInfo info = new GptPartitionInfo();
                    info.Name = name;
                    info.StartLba = firstLba;
                    info.LastLba = lastLba;
                    info.NumSectors = lastLba - firstLba + 1ul;
                    return info;
                }
            }

            return null;
        }

        public void ProgramFile(int physicalPartition, ulong startSector, string filePath, ulong maxPartitionSectors, int sectorSize)
        {
            FileInfo fi = new FileInfo(filePath);
            if (!fi.Exists || fi.Length <= 0)
            {
                throw new FileNotFoundException("待写入镜像不存在或为空: " + filePath);
            }

            ulong needSectors = ((ulong)fi.Length + (ulong)sectorSize - 1ul) / (ulong)sectorSize;
            if (maxPartitionSectors > 0ul && needSectors > maxPartitionSectors)
            {
                throw new InvalidOperationException(string.Format(
                    "镜像体积 ({0} 扇区) 超过目标分区上限 ({1} 扇区)，拒绝写入！", needSectors, maxPartitionSectors));
            }

            string xml = string.Format(
                CultureInfo.InvariantCulture,
                "<?xml version=\"1.0\" encoding=\"UTF-8\" ?><data><program SECTOR_SIZE_IN_BYTES=\"{0}\" num_partition_sectors=\"{1}\" physical_partition_number=\"{2}\" start_sector=\"{3}\" filename=\"image.bin\" /></data>",
                sectorSize, needSectors, physicalPartition, startSector);

            SendFirehoseXml(xml);
            FirehoseResponse setupResp = ReadFirehoseResponse(10000, "program-setup");
            if (!setupResp.IsAck || !setupResp.RawMode)
            {
                throw new IOException(string.Format("Firehose <program> 未进入 rawmode (value={0}, rawmode={1}): {2}",
                    setupResp.Value, setupResp.RawMode, string.Join(" | ", setupResp.Logs.ToArray())));
            }

            int maxChunkSectors = Math.Max(1, MaxPayloadSizeToTarget / sectorSize);
            byte[] buf = new byte[maxChunkSectors * sectorSize];
            ulong sectorsLeft = needSectors;
            long totalBytes = (long)(needSectors * (ulong)sectorSize);
            long sentBytes = 0;

            using (FileStream fs = File.OpenRead(filePath))
            {
                while (sectorsLeft > 0ul)
                {
                    int chunkSectors = (int)Math.Min((ulong)maxChunkSectors, sectorsLeft);
                    int chunkBytes = chunkSectors * sectorSize;

                    int filled = 0;
                    while (filled < chunkBytes)
                    {
                        int r = fs.Read(buf, filled, chunkBytes - filled);
                        if (r <= 0)
                        {
                            break;
                        }
                        filled += r;
                    }
                    // Zero-pad trailing partial sector (e.g. 1320B boot.sig -> 216B zero padding)
                    if (filled < chunkBytes)
                    {
                        Array.Clear(buf, filled, chunkBytes - filled);
                    }

                    try
                    {
                        WriteAll(buf, 0, chunkBytes, 30000);
                    }
                    catch
                    {
                        // Surface any device-side Firehose NAK/log before rethrowing (qdl/src/firehose.c:836)
                        TryReadFirehoseResponse(3000);
                        throw;
                    }

                    sectorsLeft -= (ulong)chunkSectors;
                    sentBytes += chunkBytes;

                    Action<long, long> progressCb = OnProgress;
                    if (progressCb != null)
                    {
                        progressCb(sentBytes, totalBytes);
                    }
                }
            }

            FirehoseResponse doneResp = ReadFirehoseResponse(120000, "program-finish");
            if (!doneResp.IsAck)
            {
                throw new IOException(string.Format("Firehose 写入结束校验失败 (value={0}): {1}",
                    doneResp.Value, string.Join(" | ", doneResp.Logs.ToArray())));
            }
        }

        // Optional: verify flashed sectors directly via Firehose <getsha256digest>
        // (verified supported in prog_emmc_firehose_8953_ddr.mbn!)
        public string GetSha256Digest(int physicalPartition, ulong startSector, ulong numSectors, int sectorSize)
        {
            string xml = string.Format(
                CultureInfo.InvariantCulture,
                "<?xml version=\"1.0\" encoding=\"UTF-8\" ?><data><getsha256digest SECTOR_SIZE_IN_BYTES=\"{0}\" num_partition_sectors=\"{1}\" physical_partition_number=\"{2}\" start_sector=\"{3}\" /></data>",
                sectorSize, numSectors, physicalPartition, startSector);

            SendFirehoseXml(xml);
            FirehoseResponse resp = ReadFirehoseResponse(60000, "getsha256digest");
            if (!resp.IsAck)
            {
                return null;
            }

            Regex hex64 = new Regex("(?<![0-9a-fA-F])([0-9a-fA-F]{64})(?![0-9a-fA-F])");
            for (int i = 0; i < resp.Logs.Count; i++)
            {
                Match m = hex64.Match(resp.Logs[i]);
                if (m.Success)
                {
                    return m.Groups[1].Value.ToLowerInvariant();
                }
            }
            string[] attrNames = new string[] { "Digest", "SHA256", "sha256" };
            for (int i = 0; i < attrNames.Length; i++)
            {
                string av;
                if (resp.Attributes.TryGetValue(attrNames[i], out av))
                {
                    Match m = hex64.Match(av);
                    if (m.Success)
                    {
                        return m.Groups[1].Value.ToLowerInvariant();
                    }
                }
            }
            return null;
        }

        public static string ComputeSectorPaddedSha256(string filePath, int sectorSize)
        {
            using (SHA256 sha = SHA256.Create())
            using (FileStream fs = File.OpenRead(filePath))
            {
                byte[] buf = new byte[65536];
                long total = 0;
                int n;
                while ((n = fs.Read(buf, 0, buf.Length)) > 0)
                {
                    sha.TransformBlock(buf, 0, n, null, 0);
                    total += n;
                }
                int rem = (int)(total % sectorSize);
                if (rem != 0)
                {
                    byte[] pad = new byte[sectorSize - rem];
                    sha.TransformBlock(pad, 0, pad.Length, null, 0);
                }
                sha.TransformFinalBlock(new byte[0], 0, 0);
                return BitConverter.ToString(sha.Hash).Replace("-", "").ToLowerInvariant();
            }
        }


        private static void WriteLE64(byte[] buf, int off, ulong val)
        {
            WriteLE32(buf, off, (uint)(val & 0xFFFFFFFFul));
            WriteLE32(buf, off + 4, (uint)(val >> 32));
        }

        private static readonly uint[] CRC32_TABLE = BuildCrc32Table();

        private static uint[] BuildCrc32Table()
        {
            uint[] tbl = new uint[256];
            for (uint i = 0; i < 256u; i++)
            {
                uint c = i;
                for (int k = 0; k < 8; k++)
                {
                    c = ((c & 1u) != 0u) ? (0xEDB88320u ^ (c >> 1)) : (c >> 1);
                }
                tbl[i] = c;
            }
            return tbl;
        }

        public static uint ComputeCrc32(byte[] buf, int offset, int count)
        {
            uint crc = 0xFFFFFFFFu;
            int end = offset + count;
            for (int i = offset; i < end; i++)
            {
                crc = CRC32_TABLE[(crc ^ buf[i]) & 0xFFu] ^ (crc >> 8);
            }
            return crc ^ 0xFFFFFFFFu;
        }

        public Dictionary<string, GptPartitionInfo> ReadAllGptPartitions()
        {
            byte[] gpt = ReadSectors(0, 0ul, 34u, SectorSize);
            return ParseGptBuffer(gpt);
        }

        private Dictionary<string, GptPartitionInfo> ParseGptBuffer(byte[] gpt)
        {
            if (gpt.Length < 1024)
            {
                throw new InvalidDataException("读取到的 GPT 数据不足 1024 字节。");
            }
            string sig = Encoding.ASCII.GetString(gpt, 512, 8);
            if (!string.Equals(sig, "EFI PART", StringComparison.Ordinal))
            {
                throw new InvalidDataException(string.Format("LBA 1 未发现有效 EFI PART 签名 (实际: '{0}')。", sig));
            }
            ulong entryLba = ReadLE64(gpt, 512 + 72);
            uint numEntries = ReadLE32(gpt, 512 + 80);
            uint entrySize = ReadLE32(gpt, 512 + 84);
            if (entrySize < 128u || entrySize > 512u || numEntries == 0u || numEntries > 1024u)
            {
                throw new InvalidDataException(string.Format("GPT 分区表头参数异常 (num={0}, size={1})。", numEntries, entrySize));
            }

            byte[] entryBuf = gpt;
            int entryBase;
            ulong tableBytes = (ulong)numEntries * (ulong)entrySize;
            ulong tableSectors = (tableBytes + (ulong)SectorSize - 1ul) / (ulong)SectorSize;
            if (entryLba + tableSectors <= 34ul)
            {
                entryBase = (int)(entryLba * (ulong)SectorSize);
            }
            else
            {
                entryBuf = ReadSectors(0, entryLba, (uint)tableSectors, SectorSize);
                entryBase = 0;
            }

            Dictionary<string, GptPartitionInfo> map = new Dictionary<string, GptPartitionInfo>(StringComparer.Ordinal);
            for (uint i = 0; i < numEntries; i++)
            {
                int off = entryBase + (int)(i * entrySize);
                if (off + 128 > entryBuf.Length)
                {
                    break;
                }
                bool zeroGuid = true;
                for (int b = 0; b < 16; b++)
                {
                    if (entryBuf[off + b] != 0)
                    {
                        zeroGuid = false;
                        break;
                    }
                }
                if (zeroGuid)
                {
                    continue;
                }
                ulong firstLba = ReadLE64(entryBuf, off + 32);
                ulong lastLba = ReadLE64(entryBuf, off + 40);
                if (lastLba < firstLba)
                {
                    continue;
                }
                string rawName = Encoding.Unicode.GetString(entryBuf, off + 56, 72);
                int nul = rawName.IndexOf('\0');
                string name = nul >= 0 ? rawName.Substring(0, nul) : rawName;
                GptPartitionInfo info = new GptPartitionInfo();
                info.Name = name;
                info.StartLba = firstLba;
                info.LastLba = lastLba;
                info.NumSectors = lastLba - firstLba + 1ul;
                map[name] = info;
            }
            return map;
        }

        // CRITICAL SAFETY: NEVER use Firehose <erase> on MSM8953 prog_emmc_firehose_8953_ddr.mbn!
        // That programmer ignores start_sector/num_partition_sectors on <erase> and wipes ALL of LUN 0.
        // Always zero specific target sectors via <program> instead.
        public void ZeroSectors(int physicalPartition, ulong startSector, ulong numSectors, int sectorSize)
        {
            if (numSectors == 0ul)
            {
                return;
            }
            if (startSector < 34ul)
            {
                throw new InvalidOperationException("安全拦截：拒绝向 GPT 保护区 (LBA < 34) 写零！");
            }

            string xml = string.Format(
                CultureInfo.InvariantCulture,
                "<?xml version=\"1.0\" encoding=\"UTF-8\" ?><data><program SECTOR_SIZE_IN_BYTES=\"{0}\" num_partition_sectors=\"{1}\" physical_partition_number=\"{2}\" start_sector=\"{3}\" filename=\"zero.bin\" /></data>",
                sectorSize, numSectors, physicalPartition, startSector);

            SendFirehoseXml(xml);
            FirehoseResponse setupResp = ReadFirehoseResponse(10000, "zero-setup");
            if (!setupResp.IsAck || !setupResp.RawMode)
            {
                throw new IOException(string.Format("Firehose 清零未进入 rawmode (value={0}): {1}",
                    setupResp.Value, string.Join(" | ", setupResp.Logs.ToArray())));
            }

            int maxChunkSectors = Math.Max(1, MaxPayloadSizeToTarget / sectorSize);
            byte[] zeros = new byte[maxChunkSectors * sectorSize];
            ulong left = numSectors;
            while (left > 0ul)
            {
                int sCnt = (int)Math.Min((ulong)maxChunkSectors, left);
                int bCnt = sCnt * sectorSize;
                try
                {
                    WriteAll(zeros, 0, bCnt, 30000);
                }
                catch
                {
                    TryReadFirehoseResponse(3000);
                    throw;
                }
                left -= (ulong)sCnt;
            }

            FirehoseResponse doneResp = ReadFirehoseResponse(120000, "zero-finish");
            if (!doneResp.IsAck)
            {
                throw new IOException(string.Format("Firehose 清零写入结束失败 (value={0}): {1}",
                    doneResp.Value, string.Join(" | ", doneResp.Logs.ToArray())));
            }
        }

        public void ProgramBytes(int physicalPartition, ulong startSector, byte[] data, int sectorSize)
        {
            if (data == null || data.Length == 0)
            {
                throw new ArgumentException("待写入字节数据为空。");
            }
            ulong needSectors = ((ulong)data.Length + (ulong)sectorSize - 1ul) / (ulong)sectorSize;
            string xml = string.Format(
                CultureInfo.InvariantCulture,
                "<?xml version=\"1.0\" encoding=\"UTF-8\" ?><data><program SECTOR_SIZE_IN_BYTES=\"{0}\" num_partition_sectors=\"{1}\" physical_partition_number=\"{2}\" start_sector=\"{3}\" filename=\"mem.bin\" /></data>",
                sectorSize, needSectors, physicalPartition, startSector);

            SendFirehoseXml(xml);
            FirehoseResponse setupResp = ReadFirehoseResponse(10000, "program-bytes-setup");
            if (!setupResp.IsAck || !setupResp.RawMode)
            {
                throw new IOException(string.Format("Firehose <program> 未进入 rawmode (value={0}): {1}",
                    setupResp.Value, string.Join(" | ", setupResp.Logs.ToArray())));
            }

            int paddedLen = checked((int)(needSectors * (ulong)sectorSize));
            byte[] padded;
            if (paddedLen == data.Length)
            {
                padded = data;
            }
            else
            {
                padded = new byte[paddedLen];
                Buffer.BlockCopy(data, 0, padded, 0, data.Length);
            }

            int maxChunk = Math.Max(sectorSize, (MaxPayloadSizeToTarget / sectorSize) * sectorSize);
            int off = 0;
            while (off < paddedLen)
            {
                int chunk = Math.Min(maxChunk, paddedLen - off);
                WriteAll(padded, off, chunk, 30000);
                off += chunk;
            }

            FirehoseResponse doneResp = ReadFirehoseResponse(60000, "program-bytes-finish");
            if (!doneResp.IsAck)
            {
                throw new IOException(string.Format("Firehose 字节写入结束失败 (value={0}): {1}",
                    doneResp.Value, string.Join(" | ", doneResp.Logs.ToArray())));
            }
        }

        // Safe live Treble GPT repartitioning in 9008 mode:
        // - Backs up original LBA 0..33 to backupPath before touching disk
        // - Leaves p1..p48 100% byte-for-byte untouched
        // - If vendor (>= vendorMinSectors) already exists, returns without writing GPT
        // - If an older/smaller vendor exists immediately after userdata, expands it
        //   backwards into userdata instead of aborting
        // - Otherwise shrinks ONLY last partition userdata by vendorMinSectors (1 MiB aligned)
        //   and appends vendor; expands GPT entry count to 128 when no free slot exists
        // - Writes Primary GPT (LBA 1..33) and Backup GPT (altLba-32..altLba)
        public Dictionary<string, GptPartitionInfo> EnsureTrebleVendorGpt(string backupPath, ulong vendorMinSectors, ulong minUserdataSectors)
        {
            byte[] gpt = ReadSectors(0, 0ul, 34u, SectorSize);
            if (!string.IsNullOrEmpty(backupPath))
            {
                File.WriteAllBytes(backupPath, gpt);
                Log("已备份原机 GPT 分区表至: " + backupPath);
            }

            string sig = Encoding.ASCII.GetString(gpt, 512, 8);
            if (!string.Equals(sig, "EFI PART", StringComparison.Ordinal))
            {
                throw new InvalidDataException("实机 LBA 1 无有效 EFI PART 签名，拒绝修改分区表！");
            }

            Dictionary<string, GptPartitionInfo> parts = ParseGptBuffer(gpt);
            GptPartitionInfo existingVendor;
            bool hasVendor = parts.TryGetValue("vendor", out existingVendor);
            if (hasVendor && existingVendor.NumSectors >= vendorMinSectors)
            {
                Log(string.Format("实机已完成 Treble 扩容 (vendor={0} MiB)，无需修改 GPT。",
                    (existingVendor.NumSectors * 512ul) / (1024ul * 1024ul)));
                return parts;
            }

            uint headerSize = ReadLE32(gpt, 512 + 12);
            ulong myLba = ReadLE64(gpt, 512 + 24);
            ulong altLba = ReadLE64(gpt, 512 + 32);
            ulong firstUsable = ReadLE64(gpt, 512 + 40);
            ulong lastUsable = ReadLE64(gpt, 512 + 48);
            ulong partEntryLba = ReadLE64(gpt, 512 + 72);
            uint numEntries = ReadLE32(gpt, 512 + 80);
            uint entrySize = ReadLE32(gpt, 512 + 84);

            // The primary/backup table area is the standard 32 sectors (LBA 2..33 and
            // altLba-32..altLba-1), matching Qualcomm's stock GPT layout on P8.
            if (headerSize < 92u || headerSize > 512u || myLba != 1ul || altLba <= 100ul ||
                firstUsable < 34ul || partEntryLba != 2ul || entrySize != 128u ||
                numEntries == 0u || numEntries > 128u || lastUsable >= altLba - 32ul)
            {
                throw new InvalidDataException(string.Format(
                    "GPT 参数不符合安全扩容前提 (hsz={0}, my={1}, alt={2}, first={3}, last={4}, entLba={5}, num={6}, entSz={7})",
                    headerSize, myLba, altLba, firstUsable, lastUsable, partEntryLba, numEntries, entrySize));
            }

            GptPartitionInfo userdata;
            if (!parts.TryGetValue("userdata", out userdata))
            {
                throw new InvalidDataException("未在实机 GPT 中找到 userdata 分区，拒绝自动扩容！");
            }

            if (userdata.LastLba > lastUsable)
            {
                throw new InvalidOperationException(string.Format(
                    "userdata 结束扇区 ({0}) 超出 GPT lastUsable ({1})，拒绝自动扩容！",
                    userdata.LastLba, lastUsable));
            }

            // Copy the full 32-sector entry area (LBA 2..33); only the first numEntries
            // slots participate in the original GPT entry CRC.
            byte[] entryArea = new byte[32 * 512];
            Buffer.BlockCopy(gpt, 1024, entryArea, 0, entryArea.Length);

            int userdataIdx = -1;
            int vendorIdx = -1;
            int freeIdx = -1;
            for (uint i = 0; i < numEntries; i++)
            {
                int off = (int)(i * entrySize);
                bool zeroGuid = true;
                for (int b = 0; b < 16; b++)
                {
                    if (entryArea[off + b] != 0)
                    {
                        zeroGuid = false;
                        break;
                    }
                }
                if (zeroGuid)
                {
                    if (freeIdx < 0)
                    {
                        freeIdx = (int)i;
                    }
                    continue;
                }
                string rawName = Encoding.Unicode.GetString(entryArea, off + 56, 72);
                int nul = rawName.IndexOf('\0');
                string name = nul >= 0 ? rawName.Substring(0, nul) : rawName;
                if (string.Equals(name, "userdata", StringComparison.Ordinal))
                {
                    userdataIdx = (int)i;
                }
                else if (string.Equals(name, "vendor", StringComparison.Ordinal))
                {
                    vendorIdx = (int)i;
                }
            }

            if (userdataIdx < 0)
            {
                throw new InvalidOperationException("GPT 表中找不到 userdata 槽位。");
            }

            uint finalNumEntries = numEntries;
            ulong vendorStart;
            ulong vendorLast;
            ulong newUserdataLast;

            if (hasVendor)
            {
                // Older community Treble packages may have created a 512/640/768 MiB
                // vendor partition after userdata (optionally separated by a 1 MiB
                // alignment gap). Expand it backwards into the gap/userdata tail.
                if (vendorIdx < 0)
                {
                    throw new InvalidOperationException("GPT 中检测到 vendor 分区但找不到其表项槽位。");
                }
                if (existingVendor.StartLba <= userdata.LastLba)
                {
                    throw new InvalidOperationException(string.Format(
                        "检测到现有 vendor 分区容量不足 ({0} 扇区 < 所需 {1} 扇区)，且 vendor (start={2}) 位于 userdata (last={3}) 之前或与其重叠，无法安全自动扩展，已中止。",
                        existingVendor.NumSectors, vendorMinSectors, existingVendor.StartLba, userdata.LastLba));
                }
                if (existingVendor.LastLba > lastUsable || existingVendor.LastLba + 1ul < vendorMinSectors)
                {
                    throw new InvalidOperationException(string.Format(
                        "现有 vendor 分区位置异常 (LBA {0}..{1})，无法安全自动扩展，已中止。",
                        existingVendor.StartLba, existingVendor.LastLba));
                }

                vendorLast = existingVendor.LastLba;
                vendorStart = ((vendorLast + 1ul - vendorMinSectors) / 2048ul) * 2048ul;
                if (vendorStart <= userdata.StartLba || vendorStart >= existingVendor.StartLba)
                {
                    throw new InvalidOperationException(string.Format(
                        "现有 vendor 扩展边界异常 (vendorStart={0}, 旧 start={1}, userdata start={2})，已中止。",
                        vendorStart, existingVendor.StartLba, userdata.StartLba));
                }
                if (vendorStart > userdata.LastLba)
                {
                    // Only consumes the alignment gap after userdata; do not enlarge userdata backwards into it.
                    newUserdataLast = userdata.LastLba;
                }
                else
                {
                    newUserdataLast = vendorStart - 1ul;
                }

                // Ensure no other partition occupies the region taken from userdata / alignment gap.
                foreach (KeyValuePair<string, GptPartitionInfo> kv in parts)
                {
                    if (string.Equals(kv.Key, "userdata", StringComparison.Ordinal) ||
                        string.Equals(kv.Key, "vendor", StringComparison.Ordinal))
                    {
                        continue;
                    }
                    if (kv.Value.LastLba >= vendorStart && kv.Value.StartLba <= vendorLast)
                    {
                        throw new InvalidOperationException(string.Format(
                            "分区 '{0}' (LBA {1}..{2}) 与待扩展 vendor 区域 (LBA {3}..{4}) 重叠，拒绝自动扩容！",
                            kv.Key, kv.Value.StartLba, kv.Value.LastLba, vendorStart, vendorLast));
                    }
                }

                ulong newUserdataSectors = newUserdataLast - userdata.StartLba + 1ul;
                ulong actualVendorSectors = vendorLast - vendorStart + 1ul;
                if (newUserdataSectors < minUserdataSectors || actualVendorSectors < vendorMinSectors)
                {
                    throw new InvalidOperationException(string.Format(
                        "现有 vendor 扩展后空间不足 (userdata={0} 扇区, vendor={1} 扇区)，已中止。",
                        newUserdataSectors, actualVendorSectors));
                }

                WriteLE64(entryArea, userdataIdx * 128 + 40, newUserdataLast);
                WriteLE64(entryArea, vendorIdx * 128 + 32, vendorStart);

                Log(string.Format("检测到旧 vendor 分区仅 {0} MiB，自动从 userdata 尾部向前扩展至 {1} MiB (LBA {2}..{3})...",
                    (existingVendor.NumSectors * 512ul) / (1024ul * 1024ul),
                    (actualVendorSectors * 512ul) / (1024ul * 1024ul),
                    vendorStart, vendorLast));
            }
            else
            {
                // Safety: verify userdata is the very last partition on eMMC
                foreach (KeyValuePair<string, GptPartitionInfo> kv in parts)
                {
                    if (!string.Equals(kv.Key, "userdata", StringComparison.Ordinal) && kv.Value.LastLba >= userdata.StartLba)
                    {
                        throw new InvalidOperationException(string.Format(
                            "分区 '{0}' 位于 userdata 之后或重叠 (last={1}, userdata.start={2})，拒绝自动扩容！",
                            kv.Key, kv.Value.LastLba, userdata.StartLba));
                    }
                }

                if (userdata.NumSectors < vendorMinSectors + minUserdataSectors)
                {
                    throw new InvalidOperationException(string.Format(
                        "userdata 剩余空间不足以安全切分 832 MiB vendor (当前 {0} 扇区)。", userdata.NumSectors));
                }

                vendorLast = userdata.LastLba;
                vendorStart = ((vendorLast - vendorMinSectors + 1ul) / 2048ul) * 2048ul;
                newUserdataLast = vendorStart - 1ul;
                ulong newUserdataSectors = newUserdataLast - userdata.StartLba + 1ul;
                ulong actualVendorSectors = vendorLast - vendorStart + 1ul;

                if (newUserdataLast <= userdata.StartLba || newUserdataSectors < minUserdataSectors || actualVendorSectors < vendorMinSectors)
                {
                    throw new InvalidOperationException("计算的 vendor / userdata 扇区边界校验失败，已中止！");
                }

                if (freeIdx < 0)
                {
                    if (numEntries >= 128u)
                    {
                        throw new InvalidOperationException("GPT 表中没有可用的空闲分区槽位，且表项数已达 128 上限。");
                    }
                    finalNumEntries = 128u;
                    int oldBytes = (int)(numEntries * entrySize);
                    Array.Clear(entryArea, oldBytes, entryArea.Length - oldBytes);
                    freeIdx = (int)numEntries;
                    Log(string.Format("GPT 表项数由 {0} 扩展到 128，以容纳新的 vendor 分区槽位...", numEntries));
                }

                // 1) Shrink userdata LastLBA only
                WriteLE64(entryArea, userdataIdx * 128 + 40, newUserdataLast);

                // 2) Populate new vendor entry (Linux filesystem GUID 0FC63DAF-8483-4772-8E79-3D69D8477DE4)
                int vOff = freeIdx * 128;
                Array.Clear(entryArea, vOff, 128);
                byte[] linuxFsGuid = new byte[] {
                    0xAF, 0x3D, 0xC6, 0x0F, 0x83, 0x84, 0x72, 0x47,
                    0x8E, 0x79, 0x3D, 0x69, 0xD8, 0x47, 0x7D, 0xE4
                };
                byte[] uniqGuid = Guid.NewGuid().ToByteArray();
                Buffer.BlockCopy(linuxFsGuid, 0, entryArea, vOff, 16);
                Buffer.BlockCopy(uniqGuid, 0, entryArea, vOff + 16, 16);
                WriteLE64(entryArea, vOff + 32, vendorStart);
                WriteLE64(entryArea, vOff + 40, vendorLast);
                WriteLE64(entryArea, vOff + 48, 0ul);
                byte[] nameBytes = Encoding.Unicode.GetBytes("vendor");
                Buffer.BlockCopy(nameBytes, 0, entryArea, vOff + 56, nameBytes.Length);

                Log(string.Format("自动安全扩容: 从 userdata 末尾切出 {0} MiB vendor (LBA {1}..{2})，原厂 p1-p48 保持不变...",
                    (actualVendorSectors * 512ul) / (1024ul * 1024ul), vendorStart, vendorLast));
            }

            uint entriesCrc = ComputeCrc32(entryArea, 0, (int)(finalNumEntries * entrySize));

            // 3) Build Primary GPT (LBA 1..33: 1 header sector + 32 entry sectors)
            byte[] primaryHdr = new byte[512];
            Buffer.BlockCopy(gpt, 512, primaryHdr, 0, 512);
            WriteLE64(primaryHdr, 24, 1ul);
            WriteLE64(primaryHdr, 32, altLba);
            WriteLE64(primaryHdr, 72, 2ul);
            WriteLE32(primaryHdr, 80, finalNumEntries);
            WriteLE32(primaryHdr, 88, entriesCrc);
            WriteLE32(primaryHdr, 16, 0u);
            uint primaryHdrCrc = ComputeCrc32(primaryHdr, 0, (int)headerSize);
            WriteLE32(primaryHdr, 16, primaryHdrCrc);

            byte[] primaryWrite = new byte[33 * 512];
            Buffer.BlockCopy(primaryHdr, 0, primaryWrite, 0, 512);
            Buffer.BlockCopy(entryArea, 0, primaryWrite, 512, 32 * 512);

            // 4) Build Backup GPT (altLba - 32 .. altLba: 32 entry sectors + 1 backup header sector)
            ulong backupEntryLba = altLba - 32ul;
            if (backupEntryLba <= lastUsable)
            {
                throw new InvalidOperationException("Backup GPT 位置与可用区重叠，已中止！");
            }
            byte[] backupHdr = new byte[512];
            Buffer.BlockCopy(primaryHdr, 0, backupHdr, 0, 512);
            WriteLE64(backupHdr, 24, altLba);
            WriteLE64(backupHdr, 32, 1ul);
            WriteLE64(backupHdr, 72, backupEntryLba);
            WriteLE32(backupHdr, 80, finalNumEntries);
            WriteLE32(backupHdr, 88, entriesCrc);
            WriteLE32(backupHdr, 16, 0u);
            uint backupHdrCrc = ComputeCrc32(backupHdr, 0, (int)headerSize);
            WriteLE32(backupHdr, 16, backupHdrCrc);

            byte[] backupWrite = new byte[33 * 512];
            Buffer.BlockCopy(entryArea, 0, backupWrite, 0, 32 * 512);
            Buffer.BlockCopy(backupHdr, 0, backupWrite, 32 * 512, 512);

            ProgramBytes(0, 1ul, primaryWrite, SectorSize);
            ProgramBytes(0, backupEntryLba, backupWrite, SectorSize);

            // 5) Read back and verify Primary GPT CRC & partition entries
            byte[] verifyGpt = ReadSectors(0, 0ul, 34u, SectorSize);
            uint rbHdrCrc = ReadLE32(verifyGpt, 512 + 16);
            uint rbEntCrc = ReadLE32(verifyGpt, 512 + 88);
            if (rbHdrCrc != primaryHdrCrc || rbEntCrc != entriesCrc)
            {
                throw new IOException("扩容后回读 GPT CRC32 校验失败！");
            }
            Dictionary<string, GptPartitionInfo> verifyParts = ParseGptBuffer(verifyGpt);
            GptPartitionInfo vPart;
            GptPartitionInfo uPart;
            if (!verifyParts.TryGetValue("vendor", out vPart) || vPart.StartLba != vendorStart || vPart.LastLba != vendorLast ||
                !verifyParts.TryGetValue("userdata", out uPart) || uPart.LastLba != newUserdataLast)
            {
                throw new IOException("扩容后回读未匹配到预期 vendor / userdata 分区！");
            }
            Log("GPT 主/备分区表写入并回读校验通过！");
            return verifyParts;
        }

        // Streams an Android sparse image (0xED26FF3A) directly into Firehose <program> chunks.
        public void ProgramSparseFile(int physicalPartition, ulong partStartSector, string filePath, ulong partNumSectors, int sectorSize)
        {
            using (FileStream fs = File.OpenRead(filePath))
            {
                byte[] fhdr = new byte[28];
                if (fs.Read(fhdr, 0, 28) != 28)
                {
                    throw new InvalidDataException("无法读取稀疏镜像文件头: " + filePath);
                }
                uint magic = ReadLE32(fhdr, 0);
                if (magic != 0xED26FF3Au)
                {
                    // Fallback: if file is raw (non-sparse), program directly
                    ProgramFile(physicalPartition, partStartSector, filePath, partNumSectors, sectorSize);
                    return;
                }
                ushort fileHdrSz = (ushort)(fhdr[8] | (fhdr[9] << 8));
                ushort chunkHdrSz = (ushort)(fhdr[10] | (fhdr[11] << 8));
                uint blkSz = ReadLE32(fhdr, 12);
                uint totalBlks = ReadLE32(fhdr, 16);
                uint totalChunks = ReadLE32(fhdr, 20);

                if (fileHdrSz < 28 || chunkHdrSz < 12 || blkSz == 0u || (blkSz % (uint)sectorSize) != 0u)
                {
                    throw new InvalidDataException(string.Format("稀疏镜像头参数异常 (fhdr={0}, chdr={1}, blk={2})", fileHdrSz, chunkHdrSz, blkSz));
                }

                ulong sectorsPerBlock = blkSz / (uint)sectorSize;
                ulong totalSectors = (ulong)totalBlks * sectorsPerBlock;
                if (partNumSectors > 0ul && totalSectors > partNumSectors)
                {
                    throw new InvalidOperationException(string.Format(
                        "稀疏镜像总容量 ({0} 扇区) 超过分区上限 ({1} 扇区)！", totalSectors, partNumSectors));
                }

                // Pass 1: calculate total payload bytes to stream for accurate progress bar
                long totalWorkBytes = 0;
                fs.Seek(fileHdrSz, SeekOrigin.Begin);
                byte[] chdr = new byte[chunkHdrSz];
                for (uint c = 0; c < totalChunks; c++)
                {
                    if (fs.Read(chdr, 0, chunkHdrSz) != chunkHdrSz)
                    {
                        throw new EndOfStreamException("扫描稀疏块头时提前遇到文件末尾。");
                    }
                    ushort ctype = (ushort)(chdr[0] | (chdr[1] << 8));
                    uint chunkBlks = ReadLE32(chdr, 4);
                    uint totalSz = ReadLE32(chdr, 8);
                    long dataLen = (long)totalSz - (long)chunkHdrSz;
                    if (dataLen < 0)
                    {
                        throw new InvalidDataException("稀疏块长度非法。");
                    }
                    if (ctype == 0xCAC1) // RAW
                    {
                        totalWorkBytes += (long)chunkBlks * (long)blkSz;
                    }
                    else if (ctype == 0xCAC2) // FILL
                    {
                        totalWorkBytes += (long)chunkBlks * (long)blkSz;
                    }
                    if (dataLen > 0)
                    {
                        fs.Seek(dataLen, SeekOrigin.Current);
                    }
                }
                if (totalWorkBytes <= 0)
                {
                    totalWorkBytes = 1;
                }

                // Pass 2: stream RAW / FILL chunks to Firehose
                fs.Seek(fileHdrSz, SeekOrigin.Begin);
                int maxChunkSectors = Math.Max(1, MaxPayloadSizeToTarget / sectorSize);
                byte[] ioBuf = new byte[maxChunkSectors * sectorSize];
                ulong curSector = 0ul;
                long sentWorkBytes = 0;

                for (uint c = 0; c < totalChunks; c++)
                {
                    if (fs.Read(chdr, 0, chunkHdrSz) != chunkHdrSz)
                    {
                        throw new EndOfStreamException("读取稀疏块头失败。");
                    }
                    ushort ctype = (ushort)(chdr[0] | (chdr[1] << 8));
                    uint chunkBlks = ReadLE32(chdr, 4);
                    uint totalSz = ReadLE32(chdr, 8);
                    long dataLen = (long)totalSz - (long)chunkHdrSz;
                    ulong chunkSectors = (ulong)chunkBlks * sectorsPerBlock;
                    ulong chunkBytes = (ulong)chunkBlks * (ulong)blkSz;
                    if (partNumSectors > 0ul && chunkSectors > 0ul && (curSector > partNumSectors || chunkSectors > partNumSectors - curSector))
                    {
                        throw new InvalidOperationException(string.Format(
                            "稀疏块越界 (cur={0}, len={1} > limit={2})，已中止写入！",
                            curSector, chunkSectors, partNumSectors));
                    }

                    if (ctype == 0xCAC1) // CHUNK_TYPE_RAW
                    {
                        if ((ulong)dataLen != chunkBytes)
                        {
                            throw new InvalidDataException(string.Format("RAW 稀疏块大小不匹配 (data={0}, expected={1})", dataLen, chunkBytes));
                        }
                        if (chunkSectors > 0ul)
                        {
                            string xml = string.Format(
                                CultureInfo.InvariantCulture,
                                "<?xml version=\"1.0\" encoding=\"UTF-8\" ?><data><program SECTOR_SIZE_IN_BYTES=\"{0}\" num_partition_sectors=\"{1}\" physical_partition_number=\"{2}\" start_sector=\"{3}\" filename=\"sparse.bin\" /></data>",
                                sectorSize, chunkSectors, physicalPartition, partStartSector + curSector);

                            SendFirehoseXml(xml);
                            FirehoseResponse setupResp = ReadFirehoseResponse(10000, "sparse-program-setup");
                            if (!setupResp.IsAck || !setupResp.RawMode)
                            {
                                throw new IOException(string.Format("Firehose 稀疏写入未进入 rawmode (value={0}): {1}",
                                    setupResp.Value, string.Join(" | ", setupResp.Logs.ToArray())));
                            }

                            ulong left = chunkSectors;
                            while (left > 0ul)
                            {
                                int sCnt = (int)Math.Min((ulong)maxChunkSectors, left);
                                int bCnt = sCnt * sectorSize;
                                int got = 0;
                                while (got < bCnt)
                                {
                                    int r = fs.Read(ioBuf, got, bCnt - got);
                                    if (r <= 0)
                                    {
                                        throw new EndOfStreamException("读取稀疏 RAW 数据意外结束。");
                                    }
                                    got += r;
                                }
                                try
                                {
                                    WriteAll(ioBuf, 0, bCnt, 30000);
                                }
                                catch
                                {
                                    TryReadFirehoseResponse(3000);
                                    throw;
                                }
                                left -= (ulong)sCnt;
                                sentWorkBytes += bCnt;
                                Action<long, long> cb = OnProgress;
                                if (cb != null)
                                {
                                    cb(sentWorkBytes, totalWorkBytes);
                                }
                            }

                            FirehoseResponse endResp = ReadFirehoseResponse(120000, "sparse-program-finish");
                            if (!endResp.IsAck)
                            {
                                throw new IOException(string.Format("Firehose 稀疏块写入结束失败 (value={0}): {1}",
                                    endResp.Value, string.Join(" | ", endResp.Logs.ToArray())));
                            }
                        }
                        curSector += chunkSectors;
                    }
                    else if (ctype == 0xCAC2) // CHUNK_TYPE_FILL
                    {
                        byte[] fillVal = new byte[4];
                        if (dataLen != 4 || fs.Read(fillVal, 0, 4) != 4)
                        {
                            throw new InvalidDataException("FILL 稀疏块数据无效。");
                        }
                        if (chunkSectors > 0ul)
                        {
                            // Always stream FILL chunks (including 0x00000000) via <program>, NEVER <erase>!
                            string xml = string.Format(
                                CultureInfo.InvariantCulture,
                                "<?xml version=\"1.0\" encoding=\"UTF-8\" ?><data><program SECTOR_SIZE_IN_BYTES=\"{0}\" num_partition_sectors=\"{1}\" physical_partition_number=\"{2}\" start_sector=\"{3}\" filename=\"fill.bin\" /></data>",
                                sectorSize, chunkSectors, physicalPartition, partStartSector + curSector);
                            SendFirehoseXml(xml);
                            FirehoseResponse setupResp = ReadFirehoseResponse(10000, "sparse-fill-setup");
                            if (!setupResp.IsAck || !setupResp.RawMode)
                            {
                                throw new IOException("Firehose FILL 写入未进入 rawmode。");
                            }
                            for (int i = 0; i < ioBuf.Length; i += 4)
                            {
                                ioBuf[i] = fillVal[0];
                                ioBuf[i + 1] = fillVal[1];
                                ioBuf[i + 2] = fillVal[2];
                                ioBuf[i + 3] = fillVal[3];
                            }
                            ulong left = chunkSectors;
                            while (left > 0ul)
                            {
                                int sCnt = (int)Math.Min((ulong)maxChunkSectors, left);
                                int bCnt = sCnt * sectorSize;
                                try
                                {
                                    WriteAll(ioBuf, 0, bCnt, 30000);
                                }
                                catch
                                {
                                    TryReadFirehoseResponse(3000);
                                    throw;
                                }
                                left -= (ulong)sCnt;
                                sentWorkBytes += bCnt;
                                Action<long, long> cb = OnProgress;
                                if (cb != null)
                                {
                                    cb(sentWorkBytes, totalWorkBytes);
                                }
                            }
                            FirehoseResponse endResp = ReadFirehoseResponse(120000, "sparse-fill-finish");
                            if (!endResp.IsAck)
                            {
                                throw new IOException("Firehose FILL 写入结束失败。");
                            }
                        }
                        curSector += chunkSectors;
                    }
                    else if (ctype == 0xCAC3) // CHUNK_TYPE_DONT_CARE
                    {
                        if (dataLen > 0)
                        {
                            fs.Seek(dataLen, SeekOrigin.Current);
                        }
                        curSector += chunkSectors;
                    }
                    else if (ctype == 0xCAC4) // CHUNK_TYPE_CRC32
                    {
                        if (dataLen > 0)
                        {
                            fs.Seek(dataLen, SeekOrigin.Current);
                        }
                    }
                    else
                    {
                        throw new InvalidDataException(string.Format("未知稀疏块类型: 0x{0:X4}", ctype));
                    }
                }
            }
        }

        public void PowerReset(int delaySeconds)
        {
            int d = delaySeconds > 0 ? delaySeconds : 1;
            string xml = string.Format(
                CultureInfo.InvariantCulture,
                "<?xml version=\"1.0\" encoding=\"UTF-8\" ?><data><power value=\"reset\" delayinseconds=\"{0}\" /></data>", d);

            SendFirehoseXml(xml);
            try
            {
                ReadFirehoseResponse(5000, "power-reset");
                DrainFirehoseQuiet(1000);
            }
            catch (IOException)
            {
                // Device may drop off USB immediately upon reset
            }
            catch (TimeoutException)
            {
                // Device may reset before sending final ACK
            }
        }

        public void Dispose()
        {
            if (_disposed)
            {
                return;
            }
            _disposed = true;

            if (_hPort != IntPtr.Zero && _hPort != new IntPtr(-1))
            {
                CloseHandle(_hPort);
                _hPort = new IntPtr(-1);
            }
            if (_hEvent != IntPtr.Zero)
            {
                CloseHandle(_hEvent);
                _hEvent = IntPtr.Zero;
            }
            if (_ovlPtr != IntPtr.Zero)
            {
                Marshal.FreeHGlobal(_ovlPtr);
                _ovlPtr = IntPtr.Zero;
            }
        }
    }
}

'@

function Ensure-EdlEngineLoaded {
    if (-not ([System.Management.Automation.PSTypeName]'P8Edl.P8EdlClient').Type) {
        Write-Info "正在初始化内置 9008 刷机引擎..."
        try {
            Add-Type -TypeDefinition $P8EdlCSharpSource -ReferencedAssemblies @("System.Xml") -ErrorAction Stop
        } catch {
            Write-Err ("内置 9008 刷机引擎编译/加载失败：{0}" -f $_.Exception.Message)
            Write-Host "  - 常见原因：360 / 火绒 / 其他安全软件拦截了 PowerShell 动态编译（csc.exe / Add-Type）。" -ForegroundColor Yellow
            Write-Host "  - 解决：暂时退出或放行安全软件后，右键以管理员身份重新运行「一键刷机.bat」；若仍失败请拍下本窗口完整报错。" -ForegroundColor Yellow
            throw "内置 9008 刷机引擎加载失败。"
        }
    }
}

function Find-RequiredImages {
    $imgDir = Join-Path $ScriptDir "images"
    $firehose = Join-Path $ScriptDir "9008\prog_emmc_firehose_8953_ddr.mbn"
    $firehose8703n = Join-Path $ScriptDir "9008\prog_emmc_firehose_8953_ddr_8703n.mbn"
    $driverInf = Join-Path $ScriptDir "9008\driver\rwser.inf"
    if (-not (Test-Path -LiteralPath $driverInf)) {
        $driverInf = Join-Path $ScriptDir "9008\driver\qcser.inf"
    }
    $boot = Get-ChildItem -LiteralPath $imgDir -Filter "boot-signed-*.img" -File -ErrorAction SilentlyContinue | Sort-Object Name | Select-Object -Last 1
    $twrp = Get-ChildItem -LiteralPath $imgDir -Filter "twrp-*.img" -File -ErrorAction SilentlyContinue | Sort-Object Name | Select-Object -Last 1
    $sys  = Join-Path $imgDir "system.img"
    $ven  = Join-Path $imgDir "vendor.img"
    $venPatchN = Join-Path $imgDir "vendor-8703n-patch.img"
    $venPatchF = Join-Path $imgDir "vendor-8703f-patch.img"
    $cache = Join-Path $imgDir "cache.img"

    if (-not (Test-Path -LiteralPath $firehose)) { throw "缺少 9008 引导文件: 9008\prog_emmc_firehose_8953_ddr.mbn" }
    if (-not $boot) { throw "缺少签名 boot 镜像: images\boot-signed-*.img" }
    if (-not $twrp) { throw "缺少签名 TWRP 镜像: images\twrp-*.img" }
    if (-not (Test-Path -LiteralPath $sys)) { throw "缺少系统镜像: images\system.img" }
    if (-not (Test-Path -LiteralPath $ven)) { throw "缺少 vendor 镜像: images\vendor.img" }
    if (-not (Test-Path -LiteralPath $venPatchN)) { throw "缺少 TB-8703N/8703X vendor 固件布局补丁: images\vendor-8703n-patch.img" }
    if (-not (Test-Path -LiteralPath $venPatchF)) { throw "缺少 TB-8703F vendor 固件布局补丁: images\vendor-8703f-patch.img" }
    if (-not (Test-Path -LiteralPath $cache)) { throw "缺少空白 cache ext4 镜像: images\cache.img" }

    return [PSCustomObject]@{
        Firehose      = $firehose
        Firehose8703N = if (Test-Path -LiteralPath $firehose8703n) { $firehose8703n } else { "" }
        DriverInf     = $driverInf
        Boot          = $boot.FullName
        Twrp          = $twrp.FullName
        System        = $sys
        Vendor        = $ven
        VendorPatch8703N = $venPatchN
        VendorPatch8703F = $venPatchF
        Cache         = $cache
    }
}

try {
    Clear-Host
    Write-Host "=====================================================================" -ForegroundColor Cyan
    Write-Host "   联想 P8 (TB-8703F / TB-8703N / TB-8703X) LineageOS 22.2 纯 9008 一键刷机" -ForegroundColor Cyan
    Write-Host "   免 QFIL / 免 QPST / 免 ADB / 自动驱动 / 自动安全扩容 / 一步到位" -ForegroundColor Cyan
    Write-Host "=====================================================================" -ForegroundColor Cyan
    Write-Host ""

    $files = Find-RequiredImages
    Validate-SignedImg $files.Boot "Boot"
    Validate-SignedImg $files.Twrp "TWRP"
    Validate-SparseImg $files.Vendor "Vendor" $VENDOR_IMG_SHA256 $VENDOR_IMG_BLKS
    Validate-SparseImg $files.VendorPatch8703N "Vendor 补丁 (8703N/8703X)" $VENDOR_PATCH_8703N_SHA256 $VENDOR_IMG_BLKS
    Validate-SparseImg $files.VendorPatch8703F "Vendor 补丁 (8703F)" $VENDOR_PATCH_8703F_SHA256 $VENDOR_IMG_BLKS
    Validate-SparseImg $files.System "System"
    Validate-CacheImg $files.Cache "Cache"
    if ($files.Firehose8703N) {
        Write-Ok "9008 引导就绪 (双芯片自动适配: TB-8703F / TB-8703N / TB-8703X)"
    } else {
        Write-Ok "9008 引导就绪 (TB-8703F)"
    }
    Write-Host ""

    Write-Info "正在检测 9008 设备..."
    $st = Get-9008Status

    $driverErrPorts = @($st.ErrorPorts | Where-Object { $_.ErrorCode -in @(1, 28, 31, 39, 52) })
    if ($st.ComPorts.Count -eq 0 -and ($st.NoDriver.Count -gt 0 -or $driverErrPorts.Count -gt 0)) {
        if ($driverErrPorts.Count -gt 0) {
            $badDev = $driverErrPorts[0]
            Write-Warn ("检测到 9008 设备（{0}）当前驱动被系统拦截或损坏（错误码 {1}），将自动替换为内置的 2025 微软 WHQL 签名驱动！" -f $badDev.Name, $badDev.ErrorCode)
            $st = Install-Bundled9008Driver $files.DriverInf $badDev.DeviceID
        } else {
            Write-Warn "检测到平板已进入 9008 模式（$($st.NoDriver[0].Name)），但当前电脑未安装 9008 驱动！"
            $st = Install-Bundled9008Driver $files.DriverInf $st.NoDriver[0].DeviceID
        }
    }

    if ($st.ComPorts.Count -eq 0 -and $st.ErrorPorts.Count -gt 0) {
        Write-Host ""
        Show-9008PortDiagnostics $st
        Write-Host ""
        exit 1
    }

    if ($st.ComPorts.Count -eq 0 -and $st.NoDriver.Count -gt 0) {
        Write-Host ""
        Write-Err "检测到 9008 设备，但系统仍未将其识别为串口（可能被 WinUSB / libusbK / Zadig 等驱动占用，或内置驱动安装后尚未生效）。"
        foreach ($nd in $st.NoDriver) {
            Write-Host ("  - 设备: {0}" -f $nd.Name) -ForegroundColor Yellow
            Write-Host ("    实例: {0}  状态: {1}  错误码: {2}  服务: {3}" -f $nd.DeviceID, $nd.Status, $nd.ErrorCode, $nd.Service) -ForegroundColor DarkGray
        }
        Write-Host ""
        Write-Host "解决步骤：" -ForegroundColor Yellow
        Write-Host "  1. 打开设备管理器，找到该 9008 设备（可能在「通用串行总线设备」或带黄色感叹号）；"
        Write-Host "  2. 右键卸载设备；如出现「删除此设备的驱动程序软件」请勾选；"
        Write-Host "  3. 拔掉 USB 线，长按平板电源键 10 秒彻底关机；"
        Write-Host "  4. 重新按住【音量上键】插线进入 9008，再重新双击「一键刷机.bat」由脚本安装 WHQL 驱动。"
        Write-Host ""
        exit 1
    }

    if ($st.ComPorts.Count -eq 0) {
        Write-Host ""
        Write-Err "未检测到高通 9008 设备！当前不是 9008 模式，无法刷机。"
        Write-Host ""
        Write-Host "正确进入 9008 模式步骤：" -ForegroundColor Yellow
        Write-Host "  1. 将平板完全关机（或长按电源键 10 秒强制关机）；"
        Write-Host "  2. 按住【音量上键（音量+）】不放，插上连接电脑的 USB 数据线；"
        Write-Host "     （注意：音量下键进的是 Fastboot，必须按音量上键！）"
        Write-Host "  3. 屏幕保持黑屏即已进入 9008，此时重新双击「一键刷机.bat」即可。"
        Write-Host ""
        exit 1
    }

    $targetPort = Select-9008TargetPort $st

    if (Ensure-9008DriverNoSuspend $targetPort.Service $targetPort.DeviceID) {
        Wait-9008Reenter "已修改驱动 USB 自动休眠注册表，必须重新插线进入 9008 才能生效，并重置平板 Sahara 状态。"
        Write-Info "正在等待系统重新识别 9008 COM 端口..."
        $st = Wait-9008ComPorts 15
        if ($st.ComPorts.Count -eq 0) {
            Write-Host ""
            if ($st.ErrorPorts.Count -gt 0) {
                Show-9008PortDiagnostics $st
            } elseif ($st.NoDriver.Count -gt 0) {
                Write-Warn ("重新插线后系统仍只检测到未绑定串口的 9008 设备: {0}（可能被 WinUSB/libusbK 等驱动占用）。" -f $st.NoDriver[0].Name)
            }
            Write-Err "重新插线后仍未检测到可用的 9008 COM 端口，已中止。请确认长按电源键关机后按住了【音量上键】并重新运行脚本。"
            exit 1
        }
        $targetPort = Select-9008TargetPort $st
    }

    Write-Ok ("已检测到 9008 设备: {0} ({1})" -f $targetPort.ComPort, $targetPort.Name)
    Write-Host ""
    Write-Host "即将一键刷入 LineageOS 22.2 (build103) 完整系统：" -ForegroundColor Yellow
    Write-Host "  - 全新刷入（会清空平板用户数据，未扩容机器自动安全扩容，绝不触碰基带/引导）；"
    Write-Host "  - 整个过程约 2 分钟，期间请勿拔掉 USB 数据线；刷完自动重启进系统。"
    Write-Host ""
    $confirm = (Read-Host "确认开始一键刷机请输入 YES 后回车（直接回车取消）").Trim()
    if ($confirm -ne "YES") {
        Write-Info "已取消刷机。"
        exit 0
    }

    Ensure-EdlEngineLoaded

    $edl = New-Object P8Edl.P8EdlClient
    $edl.OnLog = [Action[string]]{ param($m) Write-Info $m }
    $edl.OnDeviceLog = [Action[string]]{
        param($m)
        if ($m -match 'ERROR|WARN|FAIL') { Write-Warn "  [9008] $m" }
    }

    $progState = @{ Label = ""; LastPct = -1 }
    $edl.OnProgress = [Action[long, long]]{
        param($sent, $tot)
        if ($tot -le 0) { return }
        $pct = [int][Math]::Floor(($sent * 100.0) / $tot)
        if ($pct -gt 100) { $pct = 100 }
        if ($pct -ne $progState.LastPct) {
            $progState.LastPct = $pct
            $barLen = 24
            $filled = [int][Math]::Floor(($pct * $barLen) / 100.0)
            $bar = ("#" * $filled) + ("." * ($barLen - $filled))
            Write-Host ("`r[P8-9008] {0} [{1}] {2,3}% ({3:N1} / {4:N1} MiB)   " -f $progState.Label, $bar, $pct, ($sent / 1MB), ($tot / 1MB)) -NoNewline
        }
    }

    try {
        $stNow = Get-9008Status
        if ($stNow.ComPorts.Count -eq 0) {
            if ($stNow.ErrorPorts.Count -gt 0) {
                Show-9008PortDiagnostics $stNow
            }
            throw "确认后 9008 端口 $($targetPort.ComPort) 已断开或不可用，请重新进入 9008 模式后重试。"
        }
        $matchedNow = @($stNow.ComPorts | Where-Object { $_.ComPort -eq $targetPort.ComPort })
        if ($matchedNow.Count -eq 0) {
            $targetPort = $stNow.ComPorts[0]
            Write-Warn "9008 端口已刷新为 $($targetPort.ComPort)，自动切换。"
        }
        Write-Info "步骤 1/6：连接 9008 端口 ($($targetPort.ComPort)) 并下发高通引导..."
        $edl.Open($targetPort.ComPort)
        $progBytes = [System.IO.File]::ReadAllBytes($files.Firehose)
        $prog8703nBytes = $null
        if ($files.Firehose8703N) {
            $prog8703nBytes = [System.IO.File]::ReadAllBytes($files.Firehose8703N)
        }
        [void]$edl.EnsureFirehose($progBytes, $prog8703nBytes)
        $edl.ConfigureEmmc()

        $effectiveMsmId = [uint32]$edl.DetectedMsmId
        if ($effectiveMsmId -ne 0x000460E1 -and $effectiveMsmId -ne 0x000660E1) {
            Write-Host ""
            Write-Warn ("未能通过 Sahara 自动识别芯片型号 (MSM_ID=0x{0:X6})。设备可能已处于 Firehose 模式（例如上次刷机中途退出后未重新进入 9008），此时无法自动区分 8703F 与 8703N/8703X。" -f $effectiveMsmId)
            Write-Host "为避免给 LTE 机型刷入 Wi-Fi 版 vendor 固件布局，请明确选择本机型号：" -ForegroundColor Yellow
            Write-Host "  [1] TB-8703N / TB-8703X（LTE，MSM8953）"
            Write-Host "  [2] TB-8703F（Wi-Fi，APQ8053）"
            Write-Host "  如果不确定型号：直接回车安全中止，长按电源键 10 秒关机后按住【音量上键】重新插线进入 9008，再重新运行本脚本即可自动识别。" -ForegroundColor DarkGray
            $modelSel = (Read-Host "请输入 1 或 2（直接回车安全中止）").Trim()
            if ($modelSel -eq "1") {
                $effectiveMsmId = [uint32]0x000460E1
                Write-Ok "已按用户选择使用 TB-8703N / TB-8703X (MSM8953 LTE版) 固件布局"
            } elseif ($modelSel -eq "2") {
                $effectiveMsmId = [uint32]0x000660E1
                Write-Ok "已按用户选择使用 TB-8703F (APQ8053 Wi-Fi版) 固件布局"
            } else {
                Write-Warn "未确认机型，已安全中止，未向平板写入任何数据。"
                throw "未确认机型，已中止刷机。"
            }
        }

        Write-Info "步骤 2/6：读取并检查实机分区表（未扩容自动安全扩容）..."
        $ts = Get-Date -Format "yyyyMMdd-HHmmss"
        $gptBackup = Join-Path $ScriptDir "gpt-backup-$ts.bin"
        $parts = $edl.EnsureTrebleVendorGpt($gptBackup, $VENDOR_MIN_SECTS, $MIN_USERDATA_SECT)

        foreach ($req in @("boot", "recovery", "system", "vendor", "cache", "misc", "userdata")) {
            if (-not $parts.ContainsKey($req)) {
                throw "实机 GPT 中缺少必需分区 '$req'，已安全中止！"
            }
        }

        Write-Info "步骤 3/6：写入 Boot 与 TWRP 并进行硬件 SHA256 校验..."
        $bootPart = $parts["boot"]
        $progState.Label = "写入 boot    "; $progState.LastPct = -1
        $edl.ProgramFile(0, $bootPart.StartLba, $files.Boot, $bootPart.NumSectors, 512)
        Write-Host ""
        $bootSects = [uint64][Math]::Ceiling((Get-Item -LiteralPath $files.Boot).Length / 512.0)
        $bootDevSha = $edl.GetSha256Digest(0, $bootPart.StartLba, $bootSects, 512)
        if ($bootDevSha) {
            $bootExpSha = [P8Edl.P8EdlClient]::ComputeSectorPaddedSha256($files.Boot, 512)
            if ($bootDevSha -ne $bootExpSha) { throw "boot 分区写入后硬件 SHA256 校验不一致！" }
            Write-Ok "boot 分区写入并硬件校验一致"
        }

        $recPart = $parts["recovery"]
        $progState.Label = "写入 recovery"; $progState.LastPct = -1
        $edl.ProgramFile(0, $recPart.StartLba, $files.Twrp, $recPart.NumSectors, 512)
        Write-Host ""
        $recSects = [uint64][Math]::Ceiling((Get-Item -LiteralPath $files.Twrp).Length / 512.0)
        $recDevSha = $edl.GetSha256Digest(0, $recPart.StartLba, $recSects, 512)
        if ($recDevSha) {
            $recExpSha = [P8Edl.P8EdlClient]::ComputeSectorPaddedSha256($files.Twrp, 512)
            if ($recDevSha -ne $recExpSha) { throw "recovery 分区写入后硬件 SHA256 校验不一致！" }
            Write-Ok "recovery (TWRP) 分区写入并硬件校验一致"
        }

        Write-Info "步骤 4/6：写入 vendor 分区（写入后自动适配机型固件布局）..."
        $venPart = $parts["vendor"]
        $progState.Label = "写入 vendor  "; $progState.LastPct = -1
        $edl.ProgramSparseFile(0, $venPart.StartLba, $files.Vendor, $venPart.NumSectors, 512)
        Write-Host ""
        $venPatchFile = ""
        $venPatchLabel = ""
        if ($effectiveMsmId -eq 0x000460E1) {
            $venPatchFile = $files.VendorPatch8703N
            $venPatchLabel = "TB-8703N / TB-8703X (MSM8953 LTE版)"
        } elseif ($effectiveMsmId -eq 0x000660E1) {
            $venPatchFile = $files.VendorPatch8703F
            $venPatchLabel = "TB-8703F (APQ8053 Wi-Fi版)"
        } else {
            throw ("无法确定机型 (MSM_ID=0x{0:X6})，拒绝写入 vendor 固件补丁！" -f $effectiveMsmId)
        }
        Write-Info ("机型适配: {0}，正在把 GPU ZAP 固件部署到 /vendor/firmware/ ..." -f $venPatchLabel)
        $progState.Label = "适配 vendor  "; $progState.LastPct = -1
        $edl.ProgramSparseFile(0, $venPart.StartLba, $venPatchFile, $venPart.NumSectors, 512)
        Write-Host ""
        Write-Ok ("vendor 分区写入完成并已适配 {0} 固件布局" -f $venPatchLabel)

        Write-Info "步骤 5/6：写入 system 系统分区（约 2.2 GB，请耐心等待约 1-2 分钟）..."
        $sysPart = $parts["system"]
        $progState.Label = "写入 system  "; $progState.LastPct = -1
        $edl.ProgramSparseFile(0, $sysPart.StartLba, $files.System, $sysPart.NumSectors, 512)
        Write-Host ""
        Write-Ok "system 分区写入完成"

        Write-Info "步骤 6/6：写入空白 cache ext4 文件系统并清空 misc / userdata 引导头..."
        $cachePart = $parts["cache"]
        $miscPart  = $parts["misc"]
        $dataPart  = $parts["userdata"]
        if ($cachePart.NumSectors -lt $CACHE_IMG_SECTS) {
            throw "实机 cache 分区容量异常（$($cachePart.NumSectors) 扇区 < 256 MiB），已安全中止！"
        }
        # 直接写入 256 MiB 空白 ext4（整分区 FILL 清零 + 元数据 RAW）：
        # Android 15 的 e2fs 域没有 cache_block_device 写权限，若 cache 保持清空状态，
        # fs_mgr_do_format("/cache") 会失败并触发 NEEDS_RECOVERY，导致首次开机自动重启回 TWRP。
        $progState.Label = "写入 cache   "; $progState.LastPct = -1
        $edl.ProgramSparseFile(0, $cachePart.StartLba, $files.Cache, $cachePart.NumSectors, 512)
        Write-Host ""
        $cacheHdr = $edl.ReadSectors(0, $cachePart.StartLba, [uint32]3, 512)
        if ($cacheHdr.Length -lt 1082 -or $cacheHdr[1080] -ne 0x53 -or $cacheHdr[1081] -ne 0xEF) {
            throw ("cache 分区写入后 ext4 超级块魔数校验失败（读回 {0:X2} {1:X2}）！" -f $cacheHdr[1080], $cacheHdr[1081])
        }
        Write-Ok "cache 分区已写入空白 ext4 文件系统并校验 (ext4 magic 0xEF53)"
        # Safe sector-targeted zeroing via <program> (NEVER <erase>, which wipes entire LUN 0 on MSM8953!)
        $edl.ZeroSectors(0, $miscPart.StartLba, [uint64][Math]::Min([double]$miscPart.NumSectors, 2048.0), 512)
        $edl.ZeroSectors(0, $dataPart.StartLba, [uint64][Math]::Min([double]$dataPart.NumSectors, 8192.0), 512)
        if ($dataPart.NumSectors -gt [uint64]16384) {
            $edl.ZeroSectors(0, ($dataPart.LastLba - [uint64]2047), [uint64]2048, 512)
        }
        Write-Ok "misc BCB 与 userdata 引导头已清空（userdata 由首次开机自动格式化为加密分区）"

        # Final readback gate: guarantee GPT + sbl1 are 100% intact before reboot
        $finalParts = $edl.ReadAllGptPartitions()
        foreach ($req in @("sbl1", "aboot", "boot", "recovery", "system", "vendor", "cache", "userdata")) {
            if (-not $finalParts.ContainsKey($req)) {
                throw "刷后完整性校验失败：GPT 缺少 '$req' 分区！"
            }
        }
        $sblHdr = $edl.ReadSectors(0, $finalParts["sbl1"].StartLba, [uint32]1, 512)
        if ($sblHdr[0] -ne 0x7F -or $sblHdr[1] -ne 0x45 -or $sblHdr[2] -ne 0x4C -or $sblHdr[3] -ne 0x46) {
            throw "刷后完整性校验失败：sbl1 引导头异常！"
        }
        Write-Ok "刷后 GPT 与引导完整性校验通过"

        Write-Ok "全部写入完成！正在通知平板自动重启..."
        $edl.PowerReset(1)
    } finally {
        $edl.Dispose()
    }

    Write-Host ""
    Write-Host "=====================================================================" -ForegroundColor Green
    Write-Host "   刷机全部完成！平板正在自动重启进入 LineageOS 22.2 (build103)" -ForegroundColor Green
    Write-Host "   首次开机将自动格式化加密 userdata 分区（cache 已预格式化），实测约需 3 分钟（慢的话 5 分钟），请耐心等待。" -ForegroundColor Green
    Write-Host "   若屏幕仍保持黑屏未自动重启，请直接拔掉数据线后长按电源键 10 秒开机。" -ForegroundColor Yellow
    Write-Host "=====================================================================" -ForegroundColor Green
    exit 0
} catch {
    Write-Host ""
    Write-Err $_.Exception.Message
    Write-Host ""
    Write-Warn "如果 9008 握手曾中断过一次，请长按电源键 10 秒彻底关机，再按住【音量上键】插线重新进 9008 后重试。"
    exit 1
}
