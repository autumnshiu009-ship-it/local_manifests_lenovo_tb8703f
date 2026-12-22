<#
.SYNOPSIS
    Lenovo P8 (TB-8703F / TB-8703N) LineageOS 22.2 Windows 一键安全刷机脚本（含 Treble 自动扩容）

.DESCRIPTION
    等价移植并扩展自 scripts/p8-flash.sh，专为 Windows 10/11 原生 PowerShell 5.1+ 编写：
    - 本地校验 sha256sums.txt、OTA ZIP 魔数、签名 Boot/TWRP 的 ANDROID! 魔数与末尾 1320B 原厂 boot.sig SHA256
    - 自动检测 Treble vendor 分区：未扩容机器支持一键安全切分 832 MiB vendor（仅缩容末尾 p49 userdata 切出 p50 vendor，
      绝不触碰 p1-p48 引导/基带/persist/system，操作前强制备份原始 GPT 到电脑，切分后自动重启 TWRP 重载分区表）
    - 流式分块 adb push（OTA 16MB / 镜像 2MB），逐块 SHA256 校验与自动重试，拼合后整文件校验
    - 强制验证设备处于 TWRP recovery 模式（若在正常系统可一键重启进 TWRP）
    - twrp install 同时校验退出码与错误关键字
    - dd 写入 Boot / Recovery 后精确按字节数回读分区校验 SHA256（失败立即中止并禁止重启）
    - 自动清理 /data/system/package_cache/*
    - 格式化 /data 与分区扩容均需显式二次确认
    - 重启前等待 TWRP 清除 misc BCB，防止循环回 TWRP
#>

[CmdletBinding()]
param(
    [string]$Serial = ""
)

$ErrorActionPreference = "Stop"
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path

# 安全常量（与 scripts/p8-flash.sh 及 BoardConfigCommon.mk 严格一致）
$BOOT_SIG_SHA256    = "2168e5a60b042f4960e6058c52756678be29d5a1f74f49d3225cba7d6baf4a8b"
$BOOT_SIG_LEN       = 1320
$BOOT_MAX_UNSIGNED  = 21112832
$BOOT_MAX_SIGNED    = $BOOT_MAX_UNSIGNED + $BOOT_SIG_LEN
$PARTITION_MAX      = 67108864
$MIN_SYSTEM_BYTES   = 3221225472   # 3.0 GiB (BOARD_SYSTEMIMAGE_PARTITION_SIZE)
$MIN_VENDOR_BYTES   = 872415232    # 832 MiB (BOARD_VENDORIMAGE_PARTITION_SIZE)
$VENDOR_MIN_SECTORS = 1703936      # 872415232 / 512
$MIN_USERDATA_SECT  = 8388608      # 4.0 GiB safety floor for userdata after shrink
$MMC_DEV            = "/dev/block/mmcblk0"
$BOOT_DEV           = "/dev/block/bootdevice/by-name/boot"
$RECOVERY_DEV       = "/dev/block/bootdevice/by-name/recovery"
$SYSTEM_DEV         = "/dev/block/bootdevice/by-name/system"
$VENDOR_DEV         = "/dev/block/bootdevice/by-name/vendor"
$USERDATA_DEV       = "/dev/block/bootdevice/by-name/userdata"
$MISC_DEV           = "/dev/block/bootdevice/by-name/misc"
$MAX_RETRIES        = 8

$script:AdbPath            = $null
$script:TargetSerial       = $Serial
$script:HostWorkDir        = $null
$script:RemoteCleanupPaths = New-Object System.Collections.Generic.List[string]

function Write-Info([string]$Msg) {
    Write-Host "[p8-flash] $Msg" -ForegroundColor Cyan
}

function Write-Ok([string]$Msg) {
    Write-Host "[p8-flash] $Msg" -ForegroundColor Green
}

function Write-Warn([string]$Msg) {
    Write-Host "[p8-flash] 警告: $Msg" -ForegroundColor Yellow
}

function Write-Err([string]$Msg) {
    Write-Host "[p8-flash] 错误: $Msg" -ForegroundColor Red
}

function Format-Arg([string]$Arg) {
    if ($null -eq $Arg -or $Arg.Length -eq 0) { return '""' }
    if ($Arg -notmatch '[\s"]') { return $Arg }
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append('"')
    $bs = 0
    for ($i = 0; $i -lt $Arg.Length; $i++) {
        $c = $Arg[$i]
        if ($c -eq '\') {
            $bs++
        } elseif ($c -eq '"') {
            [void]$sb.Append('\', ($bs * 2 + 1))
            [void]$sb.Append('"')
            $bs = 0
        } else {
            if ($bs -gt 0) {
                [void]$sb.Append('\', $bs)
                $bs = 0
            }
            [void]$sb.Append($c)
        }
    }
    if ($bs -gt 0) { [void]$sb.Append('\', ($bs * 2)) }
    [void]$sb.Append('"')
    return $sb.ToString()
}

function Invoke-Adb {
    param(
        [Parameter(Mandatory = $true)]
        [string[]]$Arguments,
        [switch]$NoSerial,
        [int]$TimeoutMs = 600000
    )

    $allArgs = New-Object System.Collections.Generic.List[string]
    if (-not $NoSerial -and -not [string]::IsNullOrWhiteSpace($script:TargetSerial)) {
        $allArgs.Add("-s")
        $allArgs.Add($script:TargetSerial)
    }
    foreach ($a in $Arguments) {
        $allArgs.Add($a)
    }

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $script:AdbPath
    $psi.Arguments = (($allArgs | ForEach-Object { Format-Arg $_ }) -join " ")
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    [void]$proc.Start()

    $outTask = $proc.StandardOutput.ReadToEndAsync()
    $errTask = $proc.StandardError.ReadToEndAsync()

    if (-not $proc.WaitForExit($TimeoutMs)) {
        try { $proc.Kill() } catch {}
        throw "adb 命令超时 (${TimeoutMs}ms): $($psi.Arguments)"
    }
    $proc.WaitForExit()

    return [PSCustomObject]@{
        ExitCode = $proc.ExitCode
        StdOut   = $outTask.GetAwaiter().GetResult()
        StdErr   = $errTask.GetAwaiter().GetResult()
    }
}

function Get-FileSha256([string]$Path) {
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $fs = [System.IO.File]::OpenRead($Path)
    try {
        $hashBytes = $sha.ComputeHash($fs)
        return ([System.BitConverter]::ToString($hashBytes) -replace '-', '').ToLowerInvariant()
    } finally {
        $fs.Dispose()
        $sha.Dispose()
    }
}

function Get-TailSha256([string]$Path, [int]$TailBytes) {
    $fs = [System.IO.File]::OpenRead($Path)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        if ($fs.Length -lt $TailBytes) {
            throw "文件体积小于 $TailBytes 字节: $Path"
        }
        [void]$fs.Seek(-$TailBytes, [System.IO.SeekOrigin]::End)
        $buf = New-Object byte[] $TailBytes
        $readTotal = 0
        while ($readTotal -lt $TailBytes) {
            $n = $fs.Read($buf, $readTotal, $TailBytes - $readTotal)
            if ($n -le 0) { break }
            $readTotal += $n
        }
        if ($readTotal -ne $TailBytes) {
            throw "读取文件末尾签名失败: $Path"
        }
        $hashBytes = $sha.ComputeHash($buf)
        return ([System.BitConverter]::ToString($hashBytes) -replace '-', '').ToLowerInvariant()
    } finally {
        $fs.Dispose()
        $sha.Dispose()
    }
}

function Get-HeadAscii([string]$Path, [int]$Count) {
    $fs = [System.IO.File]::OpenRead($Path)
    try {
        $buf = New-Object byte[] $Count
        $n = $fs.Read($buf, 0, $Count)
        return ([System.Text.Encoding]::ASCII.GetString($buf, 0, $n) -replace "`0", "")
    } finally {
        $fs.Dispose()
    }
}

function Find-Adb {
    $candidates = @(
        (Join-Path $ScriptDir "adb.exe"),
        (Join-Path $ScriptDir "platform-tools\adb.exe"),
        (Join-Path $env:LOCALAPPDATA "Android\Sdk\platform-tools\adb.exe"),
        "C:\platform-tools\adb.exe",
        "C:\Android\platform-tools\adb.exe"
    )
    foreach ($p in $candidates) {
        if ($p -and (Test-Path -LiteralPath $p)) {
            return (Resolve-Path -LiteralPath $p).Path
        }
    }
    $cmd = Get-Command "adb.exe" -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    $cmd2 = Get-Command "adb" -ErrorAction SilentlyContinue
    if ($cmd2) { return $cmd2.Source }
    return $null
}

function Ensure-Adb {
    $found = Find-Adb
    if ($found) {
        $script:AdbPath = $found
        Write-Ok "已检测到 ADB: $found"
        return
    }

    Write-Warn "未在本目录或系统 PATH 中找到 adb.exe。"
    Write-Host ""
    Write-Host "可选方式："
    Write-Host "  1) 手动下载 Google 官方 platform-tools-latest-windows.zip，解压后将 platform-tools 文件夹放到本脚本同目录下，再重新双击运行。"
    Write-Host "     下载地址: https://dl.google.com/android/repository/platform-tools-latest-windows.zip"
    Write-Host "  2) 现在由本脚本尝试自动下载并解压到同目录 platform-tools\（需可直连 dl.google.com 或已配置系统代理）。"
    Write-Host ""
    $ans = Read-Host "是否尝试自动下载 platform-tools？输入 Y 确认，直接回车退出"
    if ($ans -notin @("y", "Y")) {
        throw "未找到 adb.exe，请准备 platform-tools 后重试。"
    }

    $zipPath = Join-Path $ScriptDir "platform-tools-latest-windows.zip"
    $url = "https://dl.google.com/android/repository/platform-tools-latest-windows.zip"
    Write-Info "正在下载 platform-tools..."
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    Invoke-WebRequest -Uri $url -OutFile $zipPath -UseBasicParsing
    Write-Info "正在解压到 $ScriptDir ..."
    Expand-Archive -LiteralPath $zipPath -DestinationPath $ScriptDir -Force
    Remove-Item -LiteralPath $zipPath -Force -ErrorAction SilentlyContinue

    $found = Find-Adb
    if (-not $found) {
        throw "解压后仍未找到 platform-tools\adb.exe，请手动下载解压。"
    }
    $script:AdbPath = $found
    Write-Ok "ADB 已就绪: $found"
}

function Detect-ReleaseFiles {
    $ota = Get-ChildItem -LiteralPath $ScriptDir -Filter "P8-8703-*.zip" -File |
           Where-Object { $_.Name -notlike "*-release.zip" } |
           Sort-Object Name | Select-Object -Last 1
    $boot = Get-ChildItem -LiteralPath $ScriptDir -Filter "boot-signed-*.img" -File |
            Sort-Object Name | Select-Object -Last 1
    $twrp = Get-ChildItem -LiteralPath $ScriptDir -Filter "twrp-*.img" -File |
            Sort-Object Name | Select-Object -Last 1
    $sums = Join-Path $ScriptDir "sha256sums.txt"

    $firehose = $null
    $fhCandidates = @(
        (Join-Path $ScriptDir "9008\prog_emmc_firehose_8953_ddr.mbn"),
        (Join-Path $ScriptDir "prog_emmc_firehose_8953_ddr.mbn")
    )
    foreach ($cand in $fhCandidates) {
        if (Test-Path -LiteralPath $cand) {
            $firehose = $cand
            break
        }
    }
    if (-not $firehose) {
        $fhAny = Get-ChildItem -LiteralPath $ScriptDir -Filter "*firehose*8953*.mbn" -File -ErrorAction SilentlyContinue |
                 Select-Object -First 1
        if ($fhAny) { $firehose = $fhAny.FullName }
    }

    return [PSCustomObject]@{
        OtaPath      = if ($ota)  { $ota.FullName }  else { $null }
        BootPath     = if ($boot) { $boot.FullName } else { $null }
        TwrpPath     = if ($twrp) { $twrp.FullName } else { $null }
        FirehosePath = $firehose
        SumsPath     = if (Test-Path -LiteralPath $sums) { $sums } else { $null }
    }
}

function Verify-Sha256Sums([string]$SumsPath) {
    if (-not $SumsPath -or -not (Test-Path -LiteralPath $SumsPath)) {
        Write-Warn "未找到 sha256sums.txt，跳过清单校验。"
        return
    }
    Write-Info "正在按 sha256sums.txt 校验本地文件完整性（1.1 GB 文件约需数秒）..."
    $lines = Get-Content -LiteralPath $SumsPath -Encoding UTF8 | Where-Object { $_.Trim() -ne "" }
    foreach ($line in $lines) {
        if ($line -match '^([0-9a-fA-F]{64})\s+\*?(.+)$') {
            $expected = $matches[1].ToLowerInvariant()
            $fileName = $matches[2].Trim()
            $full = Join-Path $ScriptDir $fileName
            if (-not (Test-Path -LiteralPath $full)) {
                throw "清单中的文件缺失: $fileName"
            }
            $actual = Get-FileSha256 $full
            if ($actual -ne $expected) {
                throw "文件 SHA256 校验失败: $fileName`n  期望: $expected`n  实际: $actual`n请重新下载完整发布包！"
            }
            Write-Ok "  [OK] $fileName"
        }
    }
}

function Validate-OtaZip([string]$OtaPath) {
    if (-not $OtaPath -or -not (Test-Path -LiteralPath $OtaPath)) {
        throw "未找到 ROM 卡刷包（P8-8703-*.zip），请确认本脚本与刷机文件在同一目录。"
    }
    $fi = Get-Item -LiteralPath $OtaPath
    if ($fi.Length -le 1048576) {
        throw "OTA ZIP 体积异常过小 ($($fi.Length) 字节): $($fi.Name)"
    }
    $magic = Get-HeadAscii $OtaPath 2
    if ($magic -ne "PK") {
        throw "文件不是有效的 ZIP 压缩包: $($fi.Name)"
    }
    Write-Ok "OTA 包格式检查通过: $($fi.Name) ($($fi.Length) 字节)"
}

function Validate-SignedImage([string]$ImgPath, [string]$Kind) {
    if (-not $ImgPath -or -not (Test-Path -LiteralPath $ImgPath)) {
        throw "未找到 $Kind 镜像文件，请确认与本脚本在同一目录。"
    }
    $fi = Get-Item -LiteralPath $ImgPath
    $sz = $fi.Length
    if ($sz -le (2048 + $BOOT_SIG_LEN)) {
        throw "$Kind 镜像体积过小: $sz 字节"
    }
    if ($Kind -eq "boot" -and $sz -gt $BOOT_MAX_SIGNED) {
        throw "boot 镜像体积 $sz 超过允许上限 $BOOT_MAX_SIGNED 字节！"
    }
    if ($sz -gt $PARTITION_MAX) {
        throw "$Kind 镜像体积 $sz 超过 64 MiB 分区上限 ($PARTITION_MAX)！"
    }
    $magic = Get-HeadAscii $ImgPath 8
    if ($magic -ne "ANDROID!") {
        throw "$Kind 镜像缺少 ANDROID! 文件头魔数: $($fi.Name)"
    }
    $tailSha = Get-TailSha256 $ImgPath $BOOT_SIG_LEN
    if ($tailSha -ne $BOOT_SIG_SHA256) {
        throw "$Kind 镜像末尾 ${BOOT_SIG_LEN}B 原厂签名校验失败！`n  实际: $tailSha`n  期望: $BOOT_SIG_SHA256`n锁 BL 设备严禁刷入未签名或签名不匹配的镜像，已中止！"
    }
    Write-Ok "原厂签名镜像校验通过 ($Kind): $($fi.Name) ($sz 字节, boot.sig OK)"
}

function Select-AdbDevice {
    [void](Invoke-Adb -Arguments @("start-server") -NoSerial -TimeoutMs 30000)
    $res = Invoke-Adb -Arguments @("devices") -NoSerial -TimeoutMs 15000
    $lines = ($res.StdOut -split "`r?`n") | Where-Object { $_ -match '^\S+\s+(device|recovery|unauthorized|offline|sideload)' }
    $devs = @()
    foreach ($l in $lines) {
        if ($l -match '^(\S+)\s+(\S+)') {
            $devs += [PSCustomObject]@{ Serial = $matches[1]; State = $matches[2] }
        }
    }

    if ($devs.Count -eq 0) {
        $edlPorts = @(Find-Edl9008Port)
        if ($edlPorts.Count -gt 0) {
            throw "未检测到 ADB 设备，但检测到平板当前处于 9008 模式（$($edlPorts[0].ComPort)）！`n请返回主菜单先选 [6] 通过 9008 刷入配套 TWRP，重启进入 TWRP 后再选 [2] 全新刷入。"
        }
        throw "未检测到任何 ADB 设备！`n请确认：`n  1) 数据线已插稳（建议换主板后置 USB 口）；`n  2) 平板已进入 TWRP（音量上 + 电源键），或在正常系统中开启了「USB 调试」；`n  3) Windows 设备管理器中已正确安装 ADB 驱动。"
    }

    if (-not [string]::IsNullOrWhiteSpace($script:TargetSerial)) {
        $hit = $devs | Where-Object { $_.Serial -eq $script:TargetSerial } | Select-Object -First 1
        if (-not $hit) { throw "未找到指定序列号设备: $($script:TargetSerial)" }
        return $hit
    }

    if ($devs.Count -eq 1) {
        $script:TargetSerial = $devs[0].Serial
        return $devs[0]
    }

    Write-Host ""
    Write-Host "检测到多台 ADB 设备，请选择目标设备：" -ForegroundColor Yellow
    for ($i = 0; $i -lt $devs.Count; $i++) {
        Write-Host ("  [{0}] {1} ({2})" -f ($i + 1), $devs[$i].Serial, $devs[$i].State)
    }
    $pick = Read-Host "输入序号 (1-$($devs.Count))"
    $idx = 0
    if (-not [int]::TryParse($pick, [ref]$idx) -or $idx -lt 1 -or $idx -gt $devs.Count) {
        throw "设备序号无效。"
    }
    $chosen = $devs[$idx - 1]
    $script:TargetSerial = $chosen.Serial
    return $chosen
}

function Wait-ForRecoveryReady([int]$MaxTries = 35) {
    Start-Sleep -Seconds 5
    for ($i = 1; $i -le $MaxTries; $i++) {
        $st = (Invoke-Adb -Arguments @("get-state") -TimeoutMs 5000).StdOut.Trim()
        if ($st -eq "recovery") {
            Start-Sleep -Seconds 4
            return $true
        }
        Start-Sleep -Seconds 2
    }
    return $false
}

function Ensure-RecoveryState {
    $dev = Select-AdbDevice
    if ($dev.State -eq "unauthorized") {
        throw "设备 $($dev.Serial) 状态为 unauthorized，请在平板屏幕上点击「允许 USB 调试」，或直接手动重启进 TWRP 后重试。"
    }
    if ($dev.State -eq "device") {
        Write-Warn "检测到设备 $($dev.Serial) 当前处于正常开机系统。"
        $ans = Read-Host "是否自动执行 adb reboot recovery 进入 TWRP？(Y/N，默认 Y)"
        if ($ans -in @("n", "N")) {
            throw "请先手动重启平板进入 TWRP Recovery 后再运行刷机。"
        }
        Write-Info "正在重启平板进入 TWRP Recovery，请等待约 15-30 秒..."
        [void](Invoke-Adb -Arguments @("reboot", "recovery") -TimeoutMs 15000)
        if (-not (Wait-ForRecoveryReady 35)) {
            throw "等待进入 TWRP 超时。请确认平板屏幕已进入 TWRP 且驱动正常后重新运行脚本。"
        }
    }

    $state = (Invoke-Adb -Arguments @("get-state") -TimeoutMs 10000).StdOut.Trim()
    if ($state -ne "recovery") {
        throw "设备必须处于 TWRP Recovery 模式（当前状态: '$state'）。"
    }
    Write-Ok "已确认设备处于 TWRP Recovery 模式 (serial=$($script:TargetSerial))"
}

function Get-BlockDeviceBytes([string]$DevPath) {
    $cmd = "if [ -e '$DevPath' ]; then blockdev --getsize64 '$DevPath' 2>/dev/null || echo -1; else echo 0; fi"
    $res = Invoke-Adb -Arguments @("shell", $cmd) -TimeoutMs 10000
    $val = 0L
    if ($res.StdOut -match '(-?\d+)') {
        $val = [long]$matches[1]
    }
    return $val
}

function Get-DevicePartitionStatus {
    $sysBytes = Get-BlockDeviceBytes $SYSTEM_DEV
    $venBytes = Get-BlockDeviceBytes $VENDOR_DEV
    $dataBytes = Get-BlockDeviceBytes $USERDATA_DEV
    $hasVendor = ($venBytes -gt 0)
    $vendorOk = ($venBytes -ge $MIN_VENDOR_BYTES)
    $systemOk = ($sysBytes -ge $MIN_SYSTEM_BYTES)

    return [PSCustomObject]@{
        SystemBytes = $sysBytes
        VendorBytes = $venBytes
        DataBytes   = $dataBytes
        HasVendor   = $hasVendor
        VendorOk    = $vendorOk
        SystemOk    = $systemOk
    }
}

function Get-SgdiskPath {
    $res = Invoke-Adb -Arguments @("shell", "if [ -x /system/bin/sgdisk ]; then echo /system/bin/sgdisk; elif command -v sgdisk >/dev/null 2>&1; then command -v sgdisk; else echo NONE; fi") -TimeoutMs 10000
    $p = $res.StdOut.Trim()
    if ($p -eq "" -or $p -eq "NONE") { return $null }
    return $p
}

function Invoke-TrebleRepartition {
    param(
        [switch]$AlreadyConfirmed
    )

    $status = Get-DevicePartitionStatus
    if (-not $status.SystemOk) {
        throw "检测到 system 分区容量异常 ($($status.SystemBytes) 字节，小于 3.0 GiB)，不支持自动扩容，请先确认设备为 Lenovo TB-8703F/N。"
    }
    if ($status.HasVendor) {
        $vMiB = [Math]::Round($status.VendorBytes / 1MB, 1)
        if ($status.VendorOk) {
            Write-Ok "检测到设备已完成 Treble 分区扩容 (vendor = ${vMiB} MiB)，无需重复扩容。"
            return $false
        }
        throw "检测到设备已有 vendor 分区，但容量仅 ${vMiB} MiB（小于本 ROM 所需的 832 MiB）。为防误删数据，脚本不会强行覆盖已有非标准 vendor 分区，请先恢复原厂 GPT 或手动调整。"
    }

    $sgdisk = Get-SgdiskPath
    if (-not $sgdisk) {
        throw "当前 TWRP 未内置 sgdisk 工具！请先返回主菜单选 [4] 刷入本包配套 Treble TWRP，重启进入新版 TWRP 后再执行扩容。"
    }

    # 严格核对原厂 49 分区结构：p49 必须为 userdata，且不存在 p50
    Write-Info "正在读取设备 GPT 分区表并校验原厂结构..."
    $info49 = Invoke-Adb -Arguments @("shell", "'$sgdisk' --info=49 '$MMC_DEV'") -TimeoutMs 15000
    if ($info49.ExitCode -ne 0) {
        throw "读取分区 49 信息失败（该设备不是标准 49 分区原厂布局）: $($info49.StdOut) $($info49.StdErr)"
    }
    $text49 = $info49.StdOut
    if ($text49 -notmatch "Partition name:\s*'userdata'") {
        throw "安全检查失败：第 49 号分区名称不是 'userdata'！拒绝修改 GPT。`n$text49"
    }

    $info50 = Invoke-Adb -Arguments @("shell", "'$sgdisk' --info=50 '$MMC_DEV' 2>&1") -TimeoutMs 15000
    if ($info50.ExitCode -eq 0 -and ($info50.StdOut -match "First sector:")) {
        throw "安全检查失败：第 50 号分区已存在！拒绝覆盖修改 GPT。"
    }

    if ($text49 -notmatch 'First sector:\s*(\d+)' ) {
        throw "无法解析 userdata 起始扇区: $text49"
    }
    $uStart = [long]$matches[1]
    if ($text49 -notmatch 'Last sector:\s*(\d+)' ) {
        throw "无法解析 userdata 结束扇区: $text49"
    }
    $uEnd = [long]$matches[1]

    $uTypeGuid = "1B81E7E6-F50D-419B-A739-2AEEF8DA3335"
    if ($text49 -match 'Partition GUID code:\s*([0-9A-Fa-f-]+)') {
        $uTypeGuid = $matches[1].ToUpperInvariant()
    }

    # 从 userdata 末尾切出 832 MiB（1 MiB 对齐），不动 p1-p48 任何引导/基带/persist/system 分区
    $vStart = [long]([Math]::Floor(($uEnd - $VENDOR_MIN_SECTORS + 1) / 2048.0) * 2048)
    $newUEnd = $vStart - 1
    $newUSectors = $newUEnd - $uStart + 1
    $vSectors = $uEnd - $vStart + 1

    if ($newUSectors -lt $MIN_USERDATA_SECT) {
        throw "安全检查失败：切分后 userdata 剩余空间不足 4 GiB ($newUSectors 扇区)，已中止。"
    }
    if ($vSectors -lt $VENDOR_MIN_SECTORS) {
        throw "安全检查失败：计算出的 vendor 扇区数 ($vSectors) 小于 $VENDOR_MIN_SECTORS，已中止。"
    }

    $newUMiB = [Math]::Round(($newUSectors * 512.0) / 1MB, 1)
    $vMiB = [Math]::Round(($vSectors * 512.0) / 1MB, 1)

    Write-Host ""
    Write-Host "===================== Treble 分区扩容预览 =====================" -ForegroundColor Yellow
    Write-Host "  不触碰分区 : p1 - p48 (sbl1/aboot/boot/recovery/system/persist/基带 全部零改动)"
    Write-Host ("  原 p49 userdata : 扇区 {0} .. {1}" -f $uStart, $uEnd)
    Write-Host ("  新 p49 userdata : 扇区 {0} .. {1} (约 {2} MiB，保留原 GUID {3})" -f $uStart, $newUEnd, $newUMiB, $uTypeGuid)
    Write-Host ("  新 p50 vendor   : 扇区 {0} .. {1} (约 {2} MiB，满足 832 MiB 要求)" -f $vStart, $uEnd, $vMiB)
    Write-Host "  注意：扩容会清空平板内部存储 (/data)，并自动备份原始 GPT 到本目录！" -ForegroundColor Red
    Write-Host "==============================================================" -ForegroundColor Yellow

    if (-not $AlreadyConfirmed) {
        $confirm = Read-Host "如确认执行 Treble 分区扩容，请输入大写 REPART 后回车（其他任意输入取消）"
        if ($confirm -cne "REPART") {
            throw "用户取消了 Treble 分区扩容。"
        }
    }

    # 1. 强制备份原始 GPT 到电脑本地
    $stamp = Get-Date -Format "yyyyMMdd-HHmmss"
    $localGpt = Join-Path $ScriptDir ("gpt-backup-{0}-{1}.bin" -f $script:TargetSerial, $stamp)
    $remoteGpt = "/tmp/p8-gpt-backup.bin"
    Write-Info "正在备份原始 GPT 分区表到电脑: $(Split-Path -Leaf $localGpt) ..."
    $bk = Invoke-Adb -Arguments @("shell", "rm -f '$remoteGpt' && '$sgdisk' --backup='$remoteGpt' '$MMC_DEV'") -TimeoutMs 20000
    if ($bk.ExitCode -ne 0) {
        throw "备份原始 GPT 失败，为安全起见中止扩容: $($bk.StdOut) $($bk.StdErr)"
    }
    $pull = Invoke-Adb -Arguments @("pull", $remoteGpt, $localGpt) -TimeoutMs 20000
    if ($pull.ExitCode -ne 0 -or -not (Test-Path -LiteralPath $localGpt) -or (Get-Item -LiteralPath $localGpt).Length -lt 1024) {
        throw "将 GPT 备份拉取到电脑失败，为安全起见中止扩容！"
    }
    Write-Ok "原始 GPT 已安全备份至: $localGpt"

    # 2. 卸载 /sdcard 与 /data
    Write-Info "正在卸载 /sdcard、/data 与 /vendor ..."
    [void](Invoke-Adb -Arguments @("shell", "umount /sdcard 2>/dev/null || true; umount /data 2>/dev/null || true; umount /vendor 2>/dev/null || true") -TimeoutMs 20000)
    $chkMnt = Invoke-Adb -Arguments @("shell", "grep -E ' /(data|vendor) ' /proc/mounts >/dev/null && echo MOUNTED || echo UNMOUNTED") -TimeoutMs 10000
    if ($chkMnt.StdOut.Trim() -eq "MOUNTED") {
        throw "/data 或 /vendor 卸载失败，拒绝修改分区表。"
    }

    # 3. 执行单条 sgdisk 原子改表 + --verify 校验
    Write-Info "正在写入新的 GPT 分区表（p49 userdata + p50 vendor）..."
    $sgCmd = "'$sgdisk' --delete=49 --new=49:${uStart}:${newUEnd} --change-name=49:userdata --typecode=49:${uTypeGuid} --new=50:${vStart}:${uEnd} --change-name=50:vendor --typecode=50:0FC63DAF-8483-4772-8E79-3D69D8477DE4 '$MMC_DEV' && sync"
    $sgRes = Invoke-Adb -Arguments @("shell", $sgCmd) -TimeoutMs 30000
    if ($sgRes.ExitCode -ne 0) {
        throw "sgdisk 修改分区表失败 (exit=$($sgRes.ExitCode)): $($sgRes.StdOut) $($sgRes.StdErr)`n原始 GPT 备份位于: $localGpt"
    }

    $verRes = Invoke-Adb -Arguments @("shell", "'$sgdisk' --verify '$MMC_DEV'") -TimeoutMs 15000
    if ($verRes.ExitCode -ne 0 -or ($verRes.StdOut -notmatch "No problems found")) {
        Write-Warn "sgdisk --verify 输出: $($verRes.StdOut)"
    } else {
        Write-Ok "sgdisk --verify 校验通过（0 错误）！"
    }

    # 4. 重启回 TWRP 让内核重新读取 GPT，识别 /dev/block/bootdevice/by-name/vendor
    Write-Info "正在重启进入 TWRP 以重载新分区表（请等待约 15-30 秒）..."
    [void](Invoke-Adb -Arguments @("reboot", "recovery") -TimeoutMs 15000)
    if (-not (Wait-ForRecoveryReady 40)) {
        throw "重启回 TWRP 超时。请确认平板已回到 TWRP 界面后重新运行本脚本。"
    }

    $after = Get-DevicePartitionStatus
    if (-not $after.HasVendor -or -not $after.VendorOk) {
        throw "重启 TWRP 后仍未检测到有效的 vendor 分区（当前=$($after.VendorBytes) 字节），请检查 TWRP 版本是否为配套 Treble TWRP！"
    }
    Write-Ok ("新分区表已生效！vendor = {0} MiB ({1} 字节)" -f [Math]::Round($after.VendorBytes / 1MB, 1), $after.VendorBytes)

    # 5. 格式化新建的 vendor 与缩容后的 userdata，并重新挂载 /data 供后续推送 OTA 使用
    Write-Info "正在卸载并格式化新分区 vendor (ext4) 与 userdata (ext4 + encrypt)..."
    [void](Invoke-Adb -Arguments @("shell", "umount /sdcard 2>/dev/null || true; umount /data 2>/dev/null || true; umount /vendor 2>/dev/null || true") -TimeoutMs 20000)

    $mkVen = Invoke-Adb -Arguments @("shell", "mke2fs -t ext4 -b 4096 '$VENDOR_DEV'") -TimeoutMs 120000
    if ($mkVen.ExitCode -ne 0) {
        throw "格式化 vendor 分区失败: $($mkVen.StdOut) $($mkVen.StdErr)"
    }
    $mkData = Invoke-Adb -Arguments @("shell", "mke2fs -t ext4 -b 4096 -I 512 -O encrypt '$USERDATA_DEV'") -TimeoutMs 180000
    if ($mkData.ExitCode -ne 0) {
        throw "格式化 userdata 分区失败: $($mkData.StdOut) $($mkData.StdErr)"
    }

    [void](Invoke-Adb -Arguments @("shell", "mount '$USERDATA_DEV' /data 2>/dev/null || twrp mount /data 2>/dev/null || true; mkdir -p /data/media/0; [ -e /sdcard ] || ln -s /data/media/0 /sdcard 2>/dev/null || true") -TimeoutMs 20000)
    Write-Ok "Treble 分区扩容与格式化全部完成！"
    return $true
}

function Get-HostWorkDir {
    if (-not $script:HostWorkDir) {
        $dir = Join-Path ([System.IO.Path]::GetTempPath()) ("p8-flash-" + [System.Guid]::NewGuid().ToString("N").Substring(0, 8))
        [void](New-Item -ItemType Directory -Path $dir -Force)
        $script:HostWorkDir = $dir
    }
    return $script:HostWorkDir
}

function Invoke-ChunkedPush {
    param(
        [Parameter(Mandatory = $true)][string]$LocalFile,
        [Parameter(Mandatory = $true)][string]$RemotePath,
        [int]$ChunkBytes = 0
    )

    $fi = Get-Item -LiteralPath $LocalFile
    $fsize = $fi.Length
    $fsha = Get-FileSha256 $LocalFile

    if ($ChunkBytes -le 0) {
        if ($fsize -le 67108864) { $ChunkBytes = 2MB } else { $ChunkBytes = 16MB }
    }

    $totalChunks = [int][Math]::Ceiling($fsize / [double]$ChunkBytes)
    $work = Get-HostWorkDir
    $tag = [System.Guid]::NewGuid().ToString("N").Substring(0, 6)
    $remoteParent = $RemotePath.Substring(0, $RemotePath.LastIndexOf('/'))
    if ([string]::IsNullOrEmpty($remoteParent)) { $remoteParent = "/" }
    $remoteDir = "$remoteParent/.p8-flash-$tag"
    $remoteAssembled = "$remoteDir/assembled"
    $script:RemoteCleanupPaths.Add($remoteDir)

    $prep = Invoke-Adb -Arguments @("shell", "mkdir -p '$remoteDir' && : > '$remoteAssembled'") -TimeoutMs 20000
    if ($prep.ExitCode -ne 0) {
        throw "无法在设备端创建临时目录 $remoteDir（若目标是 /sdcard，请确认 TWRP 已解密并挂载 /data，或先取消锁屏密码）: $($prep.StdOut) $($prep.StdErr)"
    }

    $chunkMB = [Math]::Round($ChunkBytes / 1MB, 1)
    Write-Info ("正在分块推送 {0} ({1} 字节, 共 {2} 块 x {3} MB) -> {4}" -f $fi.Name, $fsize, $totalChunks, $chunkMB, $RemotePath)

    $fs = [System.IO.File]::OpenRead($LocalFile)
    $buf = New-Object byte[] $ChunkBytes
    $localChunk = Join-Path $work "chunk.bin"
    try {
        for ($idx = 1; $idx -le $totalChunks; $idx++) {
            $want = [int][Math]::Min($ChunkBytes, $fsize - $fs.Position)
            $readTotal = 0
            while ($readTotal -lt $want) {
                $n = $fs.Read($buf, $readTotal, $want - $readTotal)
                if ($n -le 0) { break }
                $readTotal += $n
            }
            if ($readTotal -ne $want) {
                throw "读取本地分块 $idx/$totalChunks 失败。"
            }

            $cfs = [System.IO.File]::Create($localChunk)
            try {
                $cfs.Write($buf, 0, $readTotal)
            } finally {
                $cfs.Dispose()
            }

            $csha = Get-FileSha256 $localChunk
            $remoteChunk = "{0}/chunk_{1:D4}" -f $remoteDir, $idx
            $ok = $false
            $usedAttempt = 0

            for ($attempt = 1; $attempt -le $MAX_RETRIES; $attempt++) {
                $usedAttempt = $attempt
                [void](Invoke-Adb -Arguments @("push", $localChunk, $remoteChunk) -TimeoutMs 180000)
                $chk = Invoke-Adb -Arguments @("shell", "sha256sum '$remoteChunk' 2>/dev/null") -TimeoutMs 60000
                $rsha = ""
                if ($chk.StdOut -match '([0-9a-fA-F]{64})') {
                    $rsha = $matches[1].ToLowerInvariant()
                }
                if ($rsha -eq $csha) {
                    $ok = $true
                    break
                }
                Write-Warn ("  分块 {0}/{1} 第 {2}/{3} 次校验不一致，正在重试..." -f $idx, $totalChunks, $attempt, $MAX_RETRIES)
                [void](Invoke-Adb -Arguments @("shell", "rm -f '$remoteChunk'") -TimeoutMs 15000)
                Start-Sleep -Seconds 1
            }

            if (-not $ok) {
                throw "分块 $idx/$totalChunks 在重试 $MAX_RETRIES 次后仍失败，请检查 USB 线或改在正常系统预推后安装。"
            }

            $app = Invoke-Adb -Arguments @("shell", "cat '$remoteChunk' >> '$remoteAssembled' && rm -f '$remoteChunk'") -TimeoutMs 60000
            if ($app.ExitCode -ne 0) {
                throw "设备端拼接分块 $idx 失败: $($app.StdOut) $($app.StdErr)"
            }
            $pct = [int]([Math]::Floor(($idx * 100.0) / $totalChunks))
            Write-Host ("  分块 {0}/{1} ({2}%) OK (第 {3} 次)" -f $idx, $totalChunks, $pct, $usedAttempt)
        }
    } finally {
        $fs.Dispose()
        Remove-Item -LiteralPath $localChunk -Force -ErrorAction SilentlyContinue
    }

    Write-Info "正在设备端校验完整文件 SHA256..."
    $fullChk = Invoke-Adb -Arguments @("shell", "sync && sha256sum '$remoteAssembled'") -TimeoutMs 180000
    $remoteSha = ""
    if ($fullChk.StdOut -match '([0-9a-fA-F]{64})') {
        $remoteSha = $matches[1].ToLowerInvariant()
    }
    if ($remoteSha -ne $fsha) {
        throw "设备端完整文件 SHA256 校验不匹配！本地=$fsha 设备=$remoteSha"
    }

    $mv = Invoke-Adb -Arguments @("shell", "mv -f '$remoteAssembled' '$RemotePath' && rm -rf '$remoteDir'") -TimeoutMs 30000
    if ($mv.ExitCode -ne 0) {
        throw "移动已校验文件到 $RemotePath 失败。"
    }
    Write-Ok "推送与整文件校验通过: $RemotePath"
}

function Flash-PartitionAndVerify {
    param(
        [Parameter(Mandatory = $true)][string]$RemoteImg,
        [Parameter(Mandatory = $true)][string]$TargetDev,
        [Parameter(Mandatory = $true)][long]$ExpectedSize,
        [Parameter(Mandatory = $true)][string]$ExpectedSha,
        [Parameter(Mandatory = $true)][string]$Label
    )

    Write-Info "正在写入 $Label 分区 ($TargetDev, $ExpectedSize 字节)..."
    $dd = Invoke-Adb -Arguments @("shell", "dd if='$RemoteImg' of='$TargetDev' bs=4096 && sync") -TimeoutMs 120000
    if ($dd.ExitCode -ne 0) {
        throw "dd 写入 $TargetDev 失败: $($dd.StdOut) $($dd.StdErr)"
    }

    Write-Info "正在精确回读 $ExpectedSize 字节校验 $Label 分区 SHA256..."
    $blocks = [long][Math]::Floor($ExpectedSize / 4096)
    $rem = [long]($ExpectedSize % 4096)
    $skipBytes = $blocks * 4096
    $verifyCmd = "if head -c 1 /dev/zero >/dev/null 2>&1; then head -c $ExpectedSize '$TargetDev' | sha256sum; else { dd if='$TargetDev' bs=4096 count=$blocks 2>/dev/null; if [ $rem -gt 0 ]; then dd if='$TargetDev' bs=1 skip=$skipBytes count=$rem 2>/dev/null; fi; } | sha256sum; fi"

    $rb = Invoke-Adb -Arguments @("shell", $verifyCmd) -TimeoutMs 120000
    $readbackSha = ""
    if ($rb.StdOut -match '([0-9a-fA-F]{64})') {
        $readbackSha = $matches[1].ToLowerInvariant()
    }
    if ($readbackSha -ne $ExpectedSha) {
        throw "严重错误：$Label 分区回读 SHA256 不一致！`n  期望: $ExpectedSha`n  实际: $readbackSha`n切勿重启设备！请立即重试刷入 $Label 分区！"
    }
    Write-Ok "$Label 分区写入与回读 SHA256 校验完全一致 ($readbackSha)"
}

function Wait-BcbCleared {
    for ($i = 1; $i -le 25; $i++) {
        $res = Invoke-Adb -Arguments @("shell", "dd if='$MISC_DEV' bs=64 count=1 2>/dev/null | tr -dc 'a-zA-Z0-9_-'") -TimeoutMs 10000
        $bcb = $res.StdOut.Trim()
        if ($bcb -like "*boot-recovery*") {
            if ($i -eq 1) {
                Write-Info "等待 TWRP 清除 misc BCB ($bcb) 以避免重启回 TWRP..."
            }
            Start-Sleep -Seconds 1
        } else {
            if ($i -gt 1) { Write-Ok "misc BCB 已在 ${i}s 后清除" }
            return
        }
    }
    Write-Warn "等待 25 秒后 misc BCB 仍非空，继续执行重启。"
}

function Invoke-FlashRomFlow {
    param(
        [Parameter(Mandatory = $true)]$Files,
        [switch]$WipeData
    )

    Validate-OtaZip $Files.OtaPath
    Validate-SignedImage $Files.BootPath "boot"
    Verify-Sha256Sums $Files.SumsPath

    if ($WipeData) {
        Write-Host ""
        Write-Host "======================== 危险操作确认 ========================" -ForegroundColor Red
        Write-Host "你选择了【全新刷入并清空数据】（若尚未 Treble 扩容，将自动切分 832 MiB vendor 分区）！" -ForegroundColor Red
        Write-Host "平板内部存储与所有应用数据将被彻底清空！同系列升级请选 [1] 保留数据升级。" -ForegroundColor Yellow
        Write-Host "==============================================================" -ForegroundColor Red
        $confirm = Read-Host "如确认清空所有数据，请输入大写 WIPE 后回车（其他任意输入取消）"
        if ($confirm -cne "WIPE") {
            Write-Warn "已取消全新刷入操作。"
            return
        }
    }

    Ensure-RecoveryState

    # 检查 Treble vendor 分区状态
    $partStatus = Get-DevicePartitionStatus
    if (-not $partStatus.HasVendor) {
        if (-not $WipeData) {
            throw "检测到设备尚未进行 Treble 分区扩容（缺少 /vendor 分区），无法执行保留数据升级！`n请返回主菜单选择 [2] 全新刷入（支持一键自动扩容 + 刷入 ROM + Boot），或先选 [5] 单独扩容。"
        }
        Write-Warn "检测到设备为原厂未扩容分区表，将自动执行 Treble 分区扩容（切出 832 MiB vendor）..."
        [void](Invoke-TrebleRepartition -AlreadyConfirmed)
    } elseif (-not $partStatus.VendorOk) {
        $vMiB = [Math]::Round($partStatus.VendorBytes / 1MB, 1)
        throw "当前 vendor 分区仅 ${vMiB} MiB，小于本 ROM 所需的 832 MiB，已中止刷机。"
    } else {
        Write-Ok ("Treble 分区检查通过 (system={0} MiB, vendor={1} MiB)" -f [Math]::Round($partStatus.SystemBytes / 1MB, 0), [Math]::Round($partStatus.VendorBytes / 1MB, 0))
    }

    $tag = [System.Guid]::NewGuid().ToString("N").Substring(0, 6)
    $remoteOta = "/sdcard/p8-ota-$tag.zip"
    $remoteBoot = "/tmp/p8-boot-$tag.img"
    $script:RemoteCleanupPaths.Add($remoteOta)
    $script:RemoteCleanupPaths.Add($remoteBoot)

    $bootFi = Get-Item -LiteralPath $Files.BootPath
    $bootSha = Get-FileSha256 $Files.BootPath

    Invoke-ChunkedPush -LocalFile $Files.OtaPath -RemotePath $remoteOta -ChunkBytes 16MB
    Invoke-ChunkedPush -LocalFile $Files.BootPath -RemotePath $remoteBoot -ChunkBytes 2MB

    Write-Info "正在通过 TWRP 安装 ROM 卡刷包（约 1-2 分钟，请勿断开 USB）..."
    $inst = Invoke-Adb -Arguments @("shell", "twrp install '$remoteOta'") -TimeoutMs 600000
    $instOut = ($inst.StdOut + "`n" + $inst.StdErr)
    $tailLines = ($instOut -split "`r?`n") | Where-Object { $_.Trim() -ne "" } | Select-Object -Last 20
    foreach ($l in $tailLines) { Write-Host "  $l" }

    if ($inst.ExitCode -ne 0) {
        throw "twrp install 退出码非零 ($($inst.ExitCode))，已中止后续写入。"
    }
    if ($instOut -match 'Error installing zip file|Updater process ended with ERROR|Failed to map file') {
        throw "twrp install 输出包含安装错误（若提示 E2001 请先完成 Treble 分区扩容），已中止后续写入。"
    }
    Write-Ok "TWRP ROM 安装成功！"

    Flash-PartitionAndVerify -RemoteImg $remoteBoot -TargetDev $BOOT_DEV -ExpectedSize $bootFi.Length -ExpectedSha $bootSha -Label "Boot"

    Write-Info "正在清理 /data/system/package_cache/* ..."
    $pc = Invoke-Adb -Arguments @("shell", "rm -rf /data/system/package_cache/*") -TimeoutMs 20000
    if ($pc.ExitCode -eq 0) {
        Write-Ok "package_cache 清理完成"
    } else {
        Write-Warn "未能清理 package_cache（可能 /data 未解密或全新格式化），继续执行。"
    }

    [void](Invoke-Adb -Arguments @("shell", "rm -f '$remoteOta' '$remoteBoot'") -TimeoutMs 20000)

    if ($WipeData) {
        Write-Info "正在卸载 /sdcard 与 /data 并格式化纯净 userdata (ext4 + encrypt)..."
        [void](Invoke-Adb -Arguments @("shell", "umount /sdcard 2>/dev/null || true; umount /data 2>/dev/null || true") -TimeoutMs 20000)
        $chkMnt = Invoke-Adb -Arguments @("shell", "grep -q ' /data ' /proc/mounts && echo MOUNTED || echo UNMOUNTED") -TimeoutMs 10000
        if ($chkMnt.StdOut.Trim() -eq "MOUNTED") {
            throw "/data 卸载失败，拒绝执行 mke2fs。请在 TWRP 界面手动 Wipe -> Format Data 后重启。"
        }
        $mkfs = Invoke-Adb -Arguments @("shell", "mke2fs -t ext4 -b 4096 -I 512 -O encrypt '$USERDATA_DEV'") -TimeoutMs 180000
        if ($mkfs.ExitCode -ne 0) {
            throw "mke2fs 格式化失败 (exit=$($mkfs.ExitCode)): $($mkfs.StdOut) $($mkfs.StdErr)"
        }
        Write-Ok "userdata 格式化完成！"
    }

    Wait-BcbCleared
    Write-Ok "全部刷机步骤与校验均已成功！正在重启平板进入系统..."
    [void](Invoke-Adb -Arguments @("reboot") -TimeoutMs 15000)
    Write-Host ""
    Write-Host "提示：首次开机实测约需 3 分钟（慢的话按 5 分钟预留）；build95 已还原原厂杜比音效与扬声器音量曲线，享受满血音效！" -ForegroundColor Green
}

function Invoke-FlashSingleImage {
    param(
        [Parameter(Mandatory = $true)][string]$ImgPath,
        [Parameter(Mandatory = $true)][string]$Kind,
        [Parameter(Mandatory = $true)][string]$TargetDev,
        [Parameter(Mandatory = $true)][string]$Label,
        [string]$RebootTarget = ""
    )

    Validate-SignedImage $ImgPath $Kind
    Ensure-RecoveryState

    $tag = [System.Guid]::NewGuid().ToString("N").Substring(0, 6)
    $remoteImg = "/tmp/p8-$Kind-$tag.img"
    $script:RemoteCleanupPaths.Add($remoteImg)

    $fi = Get-Item -LiteralPath $ImgPath
    $sha = Get-FileSha256 $ImgPath

    Invoke-ChunkedPush -LocalFile $ImgPath -RemotePath $remoteImg -ChunkBytes 2MB
    Flash-PartitionAndVerify -RemoteImg $remoteImg -TargetDev $TargetDev -ExpectedSize $fi.Length -ExpectedSha $sha -Label $Label
    [void](Invoke-Adb -Arguments @("shell", "rm -f '$remoteImg'") -TimeoutMs 15000)

    if ($RebootTarget -eq "recovery") {
        Write-Ok "$Label 刷入成功！正在重启进入新版 TWRP..."
        [void](Invoke-Adb -Arguments @("reboot", "recovery") -TimeoutMs 15000)
    } else {
        Wait-BcbCleared
        Write-Ok "$Label 刷入成功！正在重启进入系统..."
        [void](Invoke-Adb -Arguments @("reboot") -TimeoutMs 15000)
    }
}

function Find-Edl9008Port {
    $ports = @()
    try {
        $devs = Get-CimInstance -ClassName Win32_PnPEntity -ErrorAction Stop | Where-Object {
            ($_.Name -match '9008' -or $_.DeviceID -match 'VID_05C6&PID_9008') -and $_.Name -match '\(COM(\d+)\)'
        }
        foreach ($d in $devs) {
            if ($d.Name -match '\(COM(\d+)\)') {
                $ports += [PSCustomObject]@{
                    ComPort = "COM$($Matches[1])"
                    Name    = $d.Name
                }
            }
        }
    } catch {
        $devs = Get-WmiObject Win32_PnPEntity -ErrorAction SilentlyContinue | Where-Object {
            ($_.Name -match '9008' -or $_.DeviceID -match 'VID_05C6&PID_9008') -and $_.Name -match '\(COM(\d+)\)'
        }
        foreach ($d in $devs) {
            if ($d.Name -match '\(COM(\d+)\)') {
                $ports += [PSCustomObject]@{
                    ComPort = "COM$($Matches[1])"
                    Name    = $d.Name
                }
            }
        }
    }
    return $ports
}

function Resolve-EdlToolInDir([string]$Dir) {
    if ([string]::IsNullOrWhiteSpace($Dir) -or -not (Test-Path -LiteralPath $Dir)) {
        return $null
    }
    $checkDirs = @($Dir, (Join-Path $Dir "bin"))
    foreach ($d in $checkDirs) {
        if (-not (Test-Path -LiteralPath $d)) { continue }
        $emmcdl = Join-Path $d "emmcdl.exe"
        if (Test-Path -LiteralPath $emmcdl) {
            return [PSCustomObject]@{ Type = "emmcdl"; Emmcdl = $emmcdl; Dir = $d }
        }
    }
    foreach ($d in $checkDirs) {
        if (-not (Test-Path -LiteralPath $d)) { continue }
        $sahara = Join-Path $d "QSaharaServer.exe"
        $fh     = Join-Path $d "fh_loader.exe"
        if ((Test-Path -LiteralPath $sahara) -and (Test-Path -LiteralPath $fh)) {
            return [PSCustomObject]@{ Type = "qpst"; Sahara = $sahara; FhLoader = $fh; Dir = $d }
        }
    }
    return $null
}

function Find-EdlTool {
    $searchDirs = New-Object System.Collections.Generic.List[string]
    foreach ($d in @(
        (Join-Path $ScriptDir "tools\edl"),
        (Join-Path $ScriptDir "9008"),
        $ScriptDir
    )) {
        if ($d) { $searchDirs.Add($d) }
    }

    # 扫描所有本地固定盘符的常见 QPST / QFIL / MiFlash 安装目录
    $drives = @("C:\")
    try {
        $fsDrives = [System.IO.DriveInfo]::GetDrives() | Where-Object { $_.DriveType -eq "Fixed" -and $_.IsReady }
        if ($fsDrives) {
            $drives = @($fsDrives | ForEach-Object { $_.RootDirectory.FullName })
        }
    } catch {}

    $relPaths = @(
        "Program Files (x86)\Qualcomm\QPST\bin",
        "Program Files\Qualcomm\QPST\bin",
        "Program Files (x86)\Qualcomm\QFIL",
        "Program Files\Qualcomm\QFIL",
        "Qualcomm\QPST\bin",
        "Qualcomm\QFIL",
        "QPST\bin",
        "QFIL",
        "XiaoMi\XiaoMiFlash\Source\ThirdParty\Qualcomm\fh_loader"
    )
    foreach ($drv in $drives) {
        foreach ($rel in $relPaths) {
            $searchDirs.Add((Join-Path $drv $rel))
        }
    }

    # 从 Windows 注册表查找 QPST / QFIL 安装路径
    $regRoots = @(
        "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*",
        "HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*",
        "HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*"
    )
    foreach ($rr in $regRoots) {
        try {
            $items = Get-ItemProperty -Path $rr -ErrorAction SilentlyContinue | Where-Object {
                $_.DisplayName -match 'QPST|QFIL|Qualcomm'
            }
            foreach ($it in $items) {
                if ($it.InstallLocation) {
                    $searchDirs.Add($it.InstallLocation.Trim('"'))
                }
                if ($it.DisplayIcon) {
                    $iconPath = ($it.DisplayIcon -split ',')[0].Trim('"')
                    if ($iconPath -and (Test-Path -LiteralPath $iconPath)) {
                        $searchDirs.Add((Split-Path -Parent $iconPath))
                    }
                }
            }
        } catch {}
    }

    # 从开始菜单 / 桌面快捷方式解析 QFIL.exe / QPST 所在目录
    $lnkDirs = @(
        [Environment]::GetFolderPath("CommonStartMenu"),
        [Environment]::GetFolderPath("StartMenu"),
        [Environment]::GetFolderPath("CommonDesktopDirectory"),
        [Environment]::GetFolderPath("Desktop")
    )
    try {
        $wsh = New-Object -ComObject WScript.Shell
        foreach ($ld in $lnkDirs) {
            if (-not $ld -or -not (Test-Path -LiteralPath $ld)) { continue }
            $lnks = Get-ChildItem -LiteralPath $ld -Filter "*.lnk" -Recurse -ErrorAction SilentlyContinue | Where-Object {
                $_.Name -match 'QFIL|QPST'
            }
            foreach ($lnk in $lnks) {
                try {
                    $tp = $wsh.CreateShortcut($lnk.FullName).TargetPath
                    if ($tp -and (Test-Path -LiteralPath $tp)) {
                        $searchDirs.Add((Split-Path -Parent $tp))
                    }
                } catch {}
            }
        }
    } catch {}

    $seen = New-Object System.Collections.Generic.HashSet[string]([System.StringComparer]::OrdinalIgnoreCase)
    # 优先查找 QPST/QFIL (QSaharaServer + fh_loader) 或 emmcdl
    foreach ($dir in $searchDirs) {
        if ([string]::IsNullOrWhiteSpace($dir) -or -not $seen.Add($dir)) { continue }
        $hit = Resolve-EdlToolInDir $dir
        if ($hit) { return $hit }
    }

    foreach ($exeName in @("QFIL.exe", "QSaharaServer.exe", "fh_loader.exe", "emmcdl.exe")) {
        $cmd = Get-Command $exeName -ErrorAction SilentlyContinue
        if ($cmd -and $cmd.Source) {
            $hit = Resolve-EdlToolInDir (Split-Path -Parent $cmd.Source)
            if ($hit) { return $hit }
        }
    }

    return $null
}

function Invoke-EdlProcess {
    param(
        [Parameter(Mandatory = $true)][string]$ExePath,
        [Parameter(Mandatory = $true)][string[]]$Arguments,
        [Parameter(Mandatory = $true)][string]$WorkDir,
        [int]$TimeoutMs = 180000
    )

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $ExePath
    $psi.Arguments = (($Arguments | ForEach-Object { Format-Arg $_ }) -join " ")
    $psi.WorkingDirectory = $WorkDir
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true

    Write-Host ("  > {0} {1}" -f (Split-Path -Leaf $ExePath), $psi.Arguments) -ForegroundColor DarkGray

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    [void]$proc.Start()

    $outTask = $proc.StandardOutput.ReadToEndAsync()
    $errTask = $proc.StandardError.ReadToEndAsync()

    if (-not $proc.WaitForExit($TimeoutMs)) {
        try { $proc.Kill() } catch {}
        throw "9008 工具执行超时 (${TimeoutMs}ms): $(Split-Path -Leaf $ExePath)"
    }
    $proc.WaitForExit()

    $stdout = $outTask.GetAwaiter().GetResult()
    $stderr = $errTask.GetAwaiter().GetResult()
    $combined = ($stdout + "`n" + $stderr).Trim()
    if ($combined) {
        $lines = ($combined -split "`r?`n") | Where-Object { $_.Trim() -ne "" } | Select-Object -Last 25
        foreach ($l in $lines) { Write-Host "    $l" }
    }

    return [PSCustomObject]@{
        ExitCode = $proc.ExitCode
        StdOut   = $stdout
        StdErr   = $stderr
    }
}

function Get-AsciiEdlWorkDir {
    # Qualcomm QSaharaServer / fh_loader 无法处理含中文或空格的路径，强制使用纯 ASCII 临时目录
    $tag = [System.Guid]::NewGuid().ToString("N").Substring(0, 8)
    $candidates = @()
    if ($env:PUBLIC -and $env:PUBLIC -match '^[A-Za-z]:\\[\x20-\x7E]+$' -and $env:PUBLIC -notmatch '\s') {
        $candidates += (Join-Path $env:PUBLIC "p8_edl_$tag")
    }
    $sysDrive = if ($env:SystemDrive) { "$($env:SystemDrive)\" } else { "C:\" }
    $candidates += (Join-Path $sysDrive "p8_edl_$tag")
    $candidates += (Join-Path $env:TEMP "p8_edl_$tag")

    foreach ($c in $candidates) {
        try {
            New-Item -ItemType Directory -Path $c -Force | Out-Null
            return $c
        } catch {}
    }
    throw "无法创建 9008 临时工作目录。"
}

function Parse-GptPartitionByName([string]$GptBinPath, [string]$TargetName) {
    $bytes = [System.IO.File]::ReadAllBytes($GptBinPath)
    if ($bytes.Length -lt 1024) {
        throw "读取到的 GPT 数据过短（$($bytes.Length) 字节），无法解析分区表。"
    }
    $sig = [System.Text.Encoding]::ASCII.GetString($bytes, 512, 8)
    if ($sig -ne "EFI PART") {
        throw "未在 LBA 1 检测到有效的 EFI PART GPT 签名（实际: '$sig'），拒绝写入。"
    }
    $entryStartLba = [System.BitConverter]::ToUInt64($bytes, 512 + 72)
    $numEntries    = [System.BitConverter]::ToUInt32($bytes, 512 + 80)
    $entrySize     = [System.BitConverter]::ToUInt32($bytes, 512 + 84)
    $entryBase     = [int]($entryStartLba * 512)

    for ($i = 0; $i -lt $numEntries; $i++) {
        $off = $entryBase + ($i * $entrySize)
        if (($off + 128) -gt $bytes.Length) { break }
        $firstLba = [System.BitConverter]::ToUInt64($bytes, $off + 32)
        $lastLba  = [System.BitConverter]::ToUInt64($bytes, $off + 40)
        if ($firstLba -eq 0 -and $lastLba -eq 0) { continue }
        $rawName = [System.Text.Encoding]::Unicode.GetString($bytes, $off + 56, 72)
        $nulIdx = $rawName.IndexOf([char]0)
        $partName = if ($nulIdx -ge 0) { $rawName.Substring(0, $nulIdx) } else { $rawName }
        if ($partName -eq $TargetName) {
            return [PSCustomObject]@{
                Name       = $partName
                StartLba   = $firstLba
                LastLba    = $lastLba
                NumSectors = ($lastLba - $firstLba + 1)
            }
        }
    }
    return $null
}

function Invoke-EdlFlashTwrp($Files) {
    if (-not $Files.TwrpPath) {
        throw "当前目录未找到 TWRP 镜像（twrp-*.img）。"
    }
    if (-not $Files.FirehosePath) {
        throw "未找到 9008 引导文件（9008\prog_emmc_firehose_8953_ddr.mbn）。"
    }

    Validate-SignedImage $Files.TwrpPath "twrp"
    $twrpFi = Get-Item -LiteralPath $Files.TwrpPath

    $tool = Find-EdlTool
    if (-not $tool) {
        Write-Warn "未自动检测到 QFIL / QPST / emmcdl 命令行刷写工具。"
        Write-Host ""
        Write-Host "如果你已安装 QFIL / QPST（在自定义盘符或桌面目录）：" -ForegroundColor Yellow
        Write-Host "  直接把 QFIL.exe / fh_loader.exe 或其所在文件夹拖入本窗口后按回车即可！" -ForegroundColor Yellow
        Write-Host "  （直接回车取消；也可将 QSaharaServer.exe + fh_loader.exe 放入本包 9008\ 目录）"
        Write-Host ""
        $manualPath = (Read-Host "请拖入 QFIL / QPST 目录或 exe 路径（回车取消）").Trim().Trim('"')
        if ([string]::IsNullOrWhiteSpace($manualPath)) {
            Write-Info "已取消 9008 写入。本包自带引导文件 9008\$((Split-Path -Leaf $Files.FirehosePath))，也可直接用 QFIL 图形界面刷入。"
            return
        }
        if (Test-Path -LiteralPath $manualPath -PathType Leaf) {
            $manualPath = Split-Path -Parent $manualPath
        }
        $tool = Resolve-EdlToolInDir $manualPath
        if (-not $tool) {
            throw "在 '$manualPath' 中未找到 QSaharaServer.exe + fh_loader.exe（或 emmcdl.exe）。请确认选择的是 QFIL / QPST 的 bin 安装目录。"
        }
    }

    Write-Ok ("已检测到 9008 刷写工具: {0} ({1})" -f $tool.Type, $tool.Dir)
    Write-Info ("引导文件: {0}" -f $Files.FirehosePath)
    Write-Info ("目标 TWRP: {0} ({1} 字节)" -f (Split-Path -Leaf $Files.TwrpPath), $twrpFi.Length)
    Write-Host ""
    Write-Host "请让平板进入 9008 模式（完全关机 → 按住音量上键（音量+）不放插上 USB 线），然后按回车检测端口..." -ForegroundColor Yellow
    [void](Read-Host)

    $ports = @(Find-Edl9008Port)
    if ($ports.Count -eq 0) {
        throw "未检测到 Qualcomm HS-USB QDLoader 9008 端口。请确认已安装高通 9008 驱动，且平板已完全关机后按住音量上键（音量+）插线进入 9008（注意：音量下键进的是 Fastboot）。"
    }
    $targetPort = $ports[0]
    if ($ports.Count -gt 1) {
        Write-Warn "检测到多个 9008 端口："
        for ($i = 0; $i -lt $ports.Count; $i++) {
            Write-Host ("  [{0}] {1} - {2}" -f ($i + 1), $ports[$i].ComPort, $ports[$i].Name)
        }
        $sel = (Read-Host "请输入要操作的序号 (1-$($ports.Count))").Trim()
        $idx = 0
        if (-not [int]::TryParse($sel, [ref]$idx) -or $idx -lt 1 -or $idx -gt $ports.Count) {
            throw "无效选择。"
        }
        $targetPort = $ports[$idx - 1]
    }

    Write-Ok ("检测到 9008 设备: {0} ({1})" -f $targetPort.ComPort, $targetPort.Name)
    Write-Warn "即将通过 9008 将配套 TWRP 写入 recovery 分区（不会清空数据）。"
    $confirm = (Read-Host "确认写入请输入 YES 后回车").Trim()
    if ($confirm -ne "YES") {
        Write-Info "已取消 9008 写入。"
        return
    }

    $edlWork = Get-AsciiEdlWorkDir
    try {
        # 复制到纯 ASCII 短路径目录，彻底规避高通工具遇到中文/空格路径崩溃的问题
        $progLocal = Join-Path $edlWork "prog.mbn"
        $twrpLocal = Join-Path $edlWork "twrp.img"
        Copy-Item -LiteralPath $Files.FirehosePath -Destination $progLocal -Force
        Copy-Item -LiteralPath $Files.TwrpPath -Destination $twrpLocal -Force

        if ($tool.Type -eq "emmcdl") {
            Write-Info "正在使用 emmcdl 写入 recovery 分区..."
            $res = Invoke-EdlProcess -ExePath $tool.Emmcdl -Arguments @("-p", $targetPort.ComPort, "-f", "prog.mbn", "-b", "recovery", "twrp.img") -WorkDir $edlWork -TimeoutMs 180000
            if ($res.ExitCode -ne 0) {
                throw "emmcdl 写入失败（退出码 $($res.ExitCode)）。若刚进入 9008 失败过一次，请长按电源 10 秒重启并重新按住音量+插线进 9008 再试。"
            }
        } else {
            $portArg = "\\.\$($targetPort.ComPort)"

            Write-Info "步骤 1/3：通过 QSaharaServer 下发引导文件..."
            $res1 = Invoke-EdlProcess -ExePath $tool.Sahara -Arguments @("-p", $portArg, "-s", "13:prog.mbn") -WorkDir $edlWork -TimeoutMs 60000
            if ($res1.ExitCode -ne 0) {
                throw "QSaharaServer 下发引导失败（退出码 $($res1.ExitCode)）。请长按电源 10 秒关机，重新按住音量+插线进 9008 再试（同一轮 9008 握手失败一次后必须重进 9008）。"
            }
            Start-Sleep -Seconds 2

            Write-Info "步骤 2/3：读取实机 GPT 分区表并定位 recovery 扇区..."
            $readXml = Join-Path $edlWork "read_gpt.xml"
            $gptOut  = Join-Path $edlWork "gpt_live.bin"
            $readContent = @"
<?xml version="1.0" ?>
<data>
  <read SECTOR_SIZE_IN_BYTES="512" filename="gpt_live.bin" num_partition_sectors="34" physical_partition_number="0" start_sector="0"/>
</data>
"@
            [System.IO.File]::WriteAllText($readXml, $readContent, (New-Object System.Text.UTF8Encoding($false)))

            $res2 = Invoke-EdlProcess -ExePath $tool.FhLoader -Arguments @("--port=$portArg", "--memoryname=emmc", "--sendxml=read_gpt.xml", "--noprompt", "--zlpawarehost=1") -WorkDir $edlWork -TimeoutMs 60000
            if ($res2.ExitCode -ne 0 -or -not (Test-Path -LiteralPath $gptOut)) {
                throw "fh_loader 读取实机 GPT 失败（退出码 $($res2.ExitCode)）。请重新进 9008 后再试。"
            }

            $recPart = Parse-GptPartitionByName -GptBinPath $gptOut -TargetName "recovery"
            if (-not $recPart) {
                throw "未在实机 GPT 中找到 recovery 分区，已中止写入以保安全。"
            }
            $needSectors = [uint64][Math]::Ceiling($twrpFi.Length / 512.0)
            if ($needSectors -gt $recPart.NumSectors) {
                throw "TWRP 体积（$needSectors 扇区）超过 recovery 分区上限（$($recPart.NumSectors) 扇区），拒绝写入。"
            }
            Write-Ok ("已定位 recovery 分区: start_sector={0}, 总扇区={1}, 本次写入={2}" -f $recPart.StartLba, $recPart.NumSectors, $needSectors)

            Write-Info "步骤 3/3：写入 TWRP 镜像到 recovery 分区..."
            $progXml = Join-Path $edlWork "program_recovery.xml"
            $progContent = @"
<?xml version="1.0" ?>
<data>
  <program SECTOR_SIZE_IN_BYTES="512" file_sector_offset="0" filename="twrp.img" label="recovery" num_partition_sectors="$needSectors" physical_partition_number="0" sparse="false" start_sector="$($recPart.StartLba)"/>
</data>
"@
            [System.IO.File]::WriteAllText($progXml, $progContent, (New-Object System.Text.UTF8Encoding($false)))

            $res3 = Invoke-EdlProcess -ExePath $tool.FhLoader -Arguments @("--port=$portArg", "--memoryname=emmc", "--search_path=.", "--sendxml=program_recovery.xml", "--noprompt", "--showpercentagecomplete", "--zlpawarehost=1") -WorkDir $edlWork -TimeoutMs 180000
            if ($res3.ExitCode -ne 0) {
                throw "fh_loader 写入 recovery 分区失败（退出码 $($res3.ExitCode)）。"
            }
        }
    } finally {
        Remove-Item -LiteralPath $edlWork -Recurse -Force -ErrorAction SilentlyContinue
    }

    Write-Host ""
    Write-Ok "9008 写入配套 TWRP 成功！"
    Write-Host "【关键下一步】请立刻拔掉 USB 线，按住「音量上键 + 电源键」直到出现联想 Logo 后松开电源键、继续按住音量上键，直接进入 TWRP！" -ForegroundColor Yellow
    Write-Host "进入 TWRP 后重新插线，再打开本脚本选择 [2] 全新刷入（含自动扩容）即可。" -ForegroundColor Yellow
}

function Cleanup-Temp {
    if ($script:HostWorkDir -and (Test-Path -LiteralPath $script:HostWorkDir)) {
        Remove-Item -LiteralPath $script:HostWorkDir -Recurse -Force -ErrorAction SilentlyContinue
    }
    if ($script:AdbPath -and $script:RemoteCleanupPaths.Count -gt 0) {
        foreach ($rp in $script:RemoteCleanupPaths) {
            try {
                [void](Invoke-Adb -Arguments @("shell", "rm -rf '$rp'") -TimeoutMs 10000)
            } catch {}
        }
    }
}

try {
    Clear-Host
    Write-Host "=====================================================================" -ForegroundColor Cyan
    Write-Host "   联想 P8 (TB-8703F / TB-8703N) LineageOS 22.2 Windows 一键刷机" -ForegroundColor Cyan
    Write-Host "   (支持 Treble 自动扩容 / 分块校验推送 / boot.sig 校验 / 回读防砖)" -ForegroundColor Cyan
    Write-Host "=====================================================================" -ForegroundColor Cyan
    Write-Host ""

    $files = Detect-ReleaseFiles
    Write-Host "工作目录: $ScriptDir"
    Write-Host ("  ROM 包 : {0}" -f ($(if ($files.OtaPath)  { Split-Path -Leaf $files.OtaPath }  else { "未找到" })))
    Write-Host ("  Boot   : {0}" -f ($(if ($files.BootPath) { Split-Path -Leaf $files.BootPath } else { "未找到" })))
    Write-Host ("  TWRP   : {0}" -f ($(if ($files.TwrpPath) { Split-Path -Leaf $files.TwrpPath } else { "未找到" })))
    Write-Host ("  9008引导: {0}" -f ($(if ($files.FirehosePath) { Split-Path -Leaf $files.FirehosePath } else { "未找到" })))
    Write-Host ""
    Write-Host "请选择操作：" -ForegroundColor Yellow
    Write-Host "  [1] 保留数据升级刷机（推荐：已扩容且同系列 build87-94 脏刷升级）"
    Write-Host "  [2] 全新刷入（需先进入配套 TWRP；自动切分 832 MiB vendor + 刷 ROM + Boot，清空数据）"
    Write-Host "  [3] 仅刷入签名 Boot（内核更新 / 救回 Boot）"
    Write-Host "  [4] 仅刷入配套 Treble TWRP（已有旧 TWRP 时升级 TWRP）"
    Write-Host "  [5] 仅执行 Treble 分区扩容（从原厂 p49 userdata 切出 832 MiB p50 vendor，自动备份 GPT）"
    Write-Host "  [6] 9008 模式一键刷入配套 TWRP（纯新机免手动操作 QFIL，自动找 QFIL/QPST/emmcdl）"
    Write-Host "  [7] 仅校验本目录刷机包 SHA256（不连接平板）"
    Write-Host "  [0] 退出"
    Write-Host ""

    $choice = (Read-Host "请输入数字 (0-7)").Trim()
    switch ($choice) {
        "1" {
            Ensure-Adb
            Invoke-FlashRomFlow -Files $files
        }
        "2" {
            Ensure-Adb
            Invoke-FlashRomFlow -Files $files -WipeData
        }
        "3" {
            Ensure-Adb
            Invoke-FlashSingleImage -ImgPath $files.BootPath -Kind "boot" -TargetDev $BOOT_DEV -Label "Boot"
        }
        "4" {
            Ensure-Adb
            Invoke-FlashSingleImage -ImgPath $files.TwrpPath -Kind "twrp" -TargetDev $RECOVERY_DEV -Label "Recovery (TWRP)" -RebootTarget "recovery"
        }
        "5" {
            Ensure-Adb
            Ensure-RecoveryState
            [void](Invoke-TrebleRepartition)
        }
        "6" {
            Invoke-EdlFlashTwrp -Files $files
        }
        "7" {
            Verify-Sha256Sums $files.SumsPath
            if ($files.OtaPath)  { Validate-OtaZip $files.OtaPath }
            if ($files.BootPath) { Validate-SignedImage $files.BootPath "boot" }
            if ($files.TwrpPath) { Validate-SignedImage $files.TwrpPath "twrp" }
            Write-Ok "全部本地校验通过！"
        }
        "0" {
            Write-Info "已退出。"
        }
        default {
            Write-Warn "无效选项: $choice"
        }
    }
} catch {
    Write-Host ""
    Write-Err $_.Exception.Message
    exit 1
} finally {
    Cleanup-Temp
}
