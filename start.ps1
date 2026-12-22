<#
.SYNOPSIS
    通用版：把桌面客户端里「能播放但没有下载按钮」的视频抓成本地文件。

.DESCRIPTION
    原理：客户端播放器一般走 HTTPS 播放 HLS 流。本脚本在系统代理上挂一个
    mitmproxy 实例，把播放器请求过的清单/分片地址记下来，再用 .NET 的
    HttpClient 并发把分片拉完，最后无损合成一个文件。

    不需要录屏、不需要声卡回环、不碰账号。

.PARAMETER Course
    可选的分类子目录名，输出到 downloads\<Course>\。

.PARAMETER OutDir
    输出根目录，默认 <脚本目录>\downloads。

.PARAMETER Parallel
    单个视频的并发分片数，默认 16。网络不稳可降到 8。

.PARAMETER MaxWorkers
    同时下载的视频个数，默认 3。其余排队。

.PARAMETER Minutes
    自动停止时间（分钟），0 表示一直跑到 Ctrl+C。

.PARAMETER Stop
    停止抓取并还原系统代理（可另开窗口执行）。

.PARAMETER Doctor
    只做环境自检。

.PARAMETER Clean
    清除根证书、mitmproxy 配置和本工具的状态目录。

.EXAMPLE
    pwsh -File .\start.ps1

.EXAMPLE
    pwsh -File .\start.ps1 -Course 'math' -MaxWorkers 4 -Minutes 60

.EXAMPLE
    pwsh -File .\start.ps1 -Stop
#>
[CmdletBinding()]
param(
    [string]$Course,
    [string]$OutDir,
    [int]$Port = 8081,
    [int]$Parallel = 16,
    [int]$MaxWorkers = 3,
    [int]$Minutes = 0,
    [string]$Hosts = 'aliyuncs.com,alicdn.com,dingtalk,ddstatic',
    [string]$Referer = 'https://im.dingtalk.com/',
    [switch]$Stop,
    [switch]$Doctor,
    [switch]$ListTitles,
    [switch]$Clean,
    [string]$RunQueue
)

$ErrorActionPreference = 'Stop'

$Root      = $PSScriptRoot
$Worker    = Join-Path $Root 'worker.ps1'
$Addon     = Join-Path $Root 'addon\capture.py'
$StateDir  = Join-Path $Root 'state'
$Urls      = Join-Path $StateDir 'urls.txt'
$ProxyBak  = Join-Path $StateDir 'proxy.json'
$PidFile   = Join-Path $StateDir 'capture.pid'
$QueueFile = Join-Path $StateDir 'queue.txt'
$LogFile   = Join-Path $StateDir 'run.log'
$ConfDir   = Join-Path $env:USERPROFILE '.mitmproxy'
$CaFile    = Join-Path $ConfDir 'mitmproxy-ca-cert.cer'
$ProxyKey  = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings'

if (-not $OutDir) { $OutDir = Join-Path $Root 'downloads' }
if ($Course) { $OutDir = Join-Path $OutDir $Course }

New-Item -ItemType Directory -Force -Path $StateDir | Out-Null
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null

# ---------------------------------------------------------------- 输出
function Say([string]$Message, [string]$Color = 'Gray') { Write-Host $Message -ForegroundColor $Color }
function Ok([string]$Message) { Say "  [完成] $Message" 'Green' }
function Warn([string]$Message) { Say "  [注意] $Message" 'Yellow' }
function Bad([string]$Message) { Say "  [失败] $Message" 'Red' }

function Write-Log([string]$Message) {
    $line = '{0} {1}' -f (Get-Date -Format 'HH:mm:ss'), $Message
    try { Add-Content -LiteralPath $LogFile -Value $line -Encoding UTF8 } catch { }
}

# ---------------------------------------------------------------- Win32 辅助
if (-not ('DtWin' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;

public static class DtWin
{
    delegate bool EnumProc(IntPtr hWnd, IntPtr lParam);

    [DllImport("user32.dll")]
    static extern bool EnumWindows(EnumProc callback, IntPtr lParam);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    static extern int GetWindowText(IntPtr hWnd, StringBuilder text, int max);

    [DllImport("user32.dll")]
    static extern bool IsWindowVisible(IntPtr hWnd);

    [DllImport("user32.dll")]
    static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint pid);

    [DllImport("wininet.dll", SetLastError = true)]
    static extern bool InternetSetOption(IntPtr hInternet, int option, IntPtr buffer, int length);

    /// 读所有可见窗口的标题（用于把文件名对上）
    public static string[] Titles()
    {
        var result = new List<string>();
        EnumWindows((h, l) =>
        {
            if (!IsWindowVisible(h)) return true;
            var sb = new StringBuilder(512);
            if (GetWindowText(h, sb, sb.Capacity) > 0)
            {
                string text = sb.ToString().Trim();
                if (text.Length > 0) result.Add(text);
            }
            return true;
        }, IntPtr.Zero);
        return result.ToArray();
    }

    public static void RefreshProxy()
    {
        InternetSetOption(IntPtr.Zero, 39, IntPtr.Zero, 0); // SETTINGS_CHANGED
        InternetSetOption(IntPtr.Zero, 37, IntPtr.Zero, 0); // REFRESH
    }
}
'@
}

# ---------------------------------------------------------------- 依赖
function Find-MitmDump {
    $cmd = Get-Command mitmdump -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    $candidates = @(
        (Join-Path $env:LOCALAPPDATA 'Programs\Python\Python312\Scripts\mitmdump.exe'),
        (Join-Path $env:LOCALAPPDATA 'Programs\Python\Python311\Scripts\mitmdump.exe'),
        (Join-Path $env:APPDATA 'Python\Python312\Scripts\mitmdump.exe'),
        (Join-Path $env:APPDATA 'Python\Python311\Scripts\mitmdump.exe')
    )
    foreach ($path in $candidates) { if (Test-Path $path) { return $path } }
    return $null
}

function Find-Python {
    foreach ($name in @('python', 'python3', 'py')) {
        $cmd = Get-Command $name -ErrorAction SilentlyContinue
        if ($cmd) { return $cmd.Source }
    }
    return $null
}

function Install-MitmProxy {
    $python = Find-Python
    if (-not $python) {
        Bad '没找到 Python。请先装 Python 3.9+（https://www.python.org/downloads/）'
        Bad '装的时候记得勾选 "Add python.exe to PATH"，然后重跑。'
        return $null
    }
    Warn '没找到 mitmdump，尝试自动安装 mitmproxy（需要联网，约 30 秒）…'
    & $python -m pip install --user --quiet --upgrade mitmproxy 2>&1 | ForEach-Object { "      $_" }
    $found = Find-MitmDump
    if (-not $found) {
        $scripts = & $python -c "import sysconfig;print(sysconfig.get_path('scripts'))" 2>$null
        if ($scripts -and (Test-Path (Join-Path $scripts 'mitmdump.exe'))) {
            $found = Join-Path $scripts 'mitmdump.exe'
        }
    }
    if (-not $found) { Bad '自动安装失败，请手动执行: python -m pip install mitmproxy' }
    return $found
}

# ---------------------------------------------------------------- 证书
function Ensure-CaFile([string]$Mitm) {
    if (Test-Path $CaFile) { return $true }
    Say '  首次运行，正在生成根证书…' 'DarkGray'
    $null = Start-Process -FilePath $Mitm -ArgumentList @('-q', '-p', '0') -PassThru -WindowStyle Hidden
    for ($i = 0; $i -lt 20; $i++) {
        Start-Sleep -Milliseconds 400
        if (Test-Path $CaFile) { break }
    }
    Get-Process -Name mitmdump -ErrorAction SilentlyContinue |
        Where-Object { $_.MainWindowTitle -eq '' } | Stop-Process -Force -ErrorAction SilentlyContinue
    return (Test-Path $CaFile)
}

function Test-CaTrusted {
    return [bool](Get-ChildItem 'Cert:\CurrentUser\Root' -ErrorAction SilentlyContinue |
                  Where-Object { $_.Subject -match 'mitmproxy' })
}

function Install-Ca {
    if (Test-CaTrusted) { return $false }
    if (-not (Ensure-CaFile $script:Mitm)) {
        Bad '根证书生成失败，无法解密 HTTPS'
        return $false
    }
    try {
        $cert = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2 $CaFile
        $store = New-Object System.Security.Cryptography.X509Certificates.X509Store 'Root', 'CurrentUser'
        $store.Open('ReadWrite')
        $store.Add($cert)
        $store.Close()
        return $true
    } catch {
        Bad "证书安装失败: $($_.Exception.Message)"
        return $false
    }
}

function Remove-Ca {
    $found = Get-ChildItem 'Cert:\CurrentUser\Root' -ErrorAction SilentlyContinue |
             Where-Object { $_.Subject -match 'mitmproxy' }
    if (-not $found) { return $false }
    foreach ($cert in $found) {
        # 直接 Remove-Item 删当前用户根存储会弹系统确认框，脚本里没法交互，改用 certutil
        & certutil -user -delstore Root $cert.Thumbprint 2>&1 | Out-Null
        if ($LASTEXITCODE -ne 0) {
            Remove-Item -LiteralPath $cert.PSPath -Force -ErrorAction SilentlyContinue
        }
    }
    return $true
}

# ---------------------------------------------------------------- 系统代理
function Save-Proxy {
    $current = Get-ItemProperty -Path $ProxyKey -ErrorAction SilentlyContinue
    $snapshot = [pscustomobject]@{
        ProxyEnable   = [int]$current.ProxyEnable
        ProxyServer   = [string]$current.ProxyServer
        ProxyOverride = [string]$current.ProxyOverride
        AutoConfigURL = [string]$current.AutoConfigURL
    }
    $snapshot | ConvertTo-Json | Set-Content -LiteralPath $ProxyBak -Encoding UTF8
    return $snapshot
}

function Set-Proxy([int]$ListenPort) {
    Set-ItemProperty -Path $ProxyKey -Name ProxyEnable -Value 1
    Set-ItemProperty -Path $ProxyKey -Name ProxyServer -Value "127.0.0.1:$ListenPort"
    Set-ItemProperty -Path $ProxyKey -Name ProxyOverride -Value '<local>'
    [DtWin]::RefreshProxy()
}

function Restore-Proxy {
    if (-not (Test-Path $ProxyBak)) { return }
    try {
        $saved = Get-Content -LiteralPath $ProxyBak -Raw | ConvertFrom-Json
        Set-ItemProperty -Path $ProxyKey -Name ProxyEnable   -Value ([int]$saved.ProxyEnable)
        Set-ItemProperty -Path $ProxyKey -Name ProxyServer   -Value ([string]$saved.ProxyServer)
        Set-ItemProperty -Path $ProxyKey -Name ProxyOverride -Value ([string]$saved.ProxyOverride)
        if ($saved.AutoConfigURL) { Set-ItemProperty -Path $ProxyKey -Name AutoConfigURL -Value ([string]$saved.AutoConfigURL) }
        [DtWin]::RefreshProxy()
        Remove-Item -LiteralPath $ProxyBak -Force -ErrorAction SilentlyContinue
    } catch {
        Warn "还原代理时出错: $($_.Exception.Message)"
    }
}

function Stop-Proxy {
    if (Test-Path $PidFile) {
        $old = (Get-Content -LiteralPath $PidFile -TotalCount 1).Trim()
        if ($old -match '^\d+$') { Stop-Process -Id ([int]$old) -Force -ErrorAction SilentlyContinue }
        Remove-Item -LiteralPath $PidFile -Force -ErrorAction SilentlyContinue
    }
    Get-Process -Name mitmdump -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
}

# ---------------------------------------------------------------- 文件名
$script:mediaExt = '\.(mp4|mkv|mov|flv|avi|wmv|m4v|ts|m3u8)$'

function Select-PlayerTitles([string[]]$All) {
    $titles = @()
    foreach ($text in $All) {
        if (-not $text) { continue }
        if ($text -notmatch $script:mediaExt) { continue }
        # 排除本工具自己的窗口/终端标题，避免把脚本名当视频名
        if ($text -match 'PowerShell|Terminal|start\.ps1|worker\.ps1|dt-media-grab') { continue }
        $titles += $text
    }
    return $titles
}

function Get-PlayerTitles {
    return @(Select-PlayerTitles ([DtWin]::Titles()))
}

function ConvertTo-SafeName([string]$Name) {
    if (-not $Name) { return '' }
    $bad = [IO.Path]::GetInvalidFileNameChars() + [char[]]'\/:*?"<>|'
    foreach ($char in $bad) { $Name = $Name.Replace($char, '_') }
    $Name = $Name -replace '\s{2,}', ' '
    $Name = $Name.Trim(' ', '.', '_')
    if ($Name.Length -gt 120) { $Name = $Name.Substring(0, 120) }
    return $Name
}

# 每隔 2 秒采一次播放器窗口标题，取用时消费掉，避免名字串台
$script:lastTitle = ''
$script:lastTitleAt = [datetime]::MinValue
$script:titleUsed = $true

function Update-Title {
    $titles = @(Get-PlayerTitles)
    if ($titles.Count -eq 0) { return }
    $current = $titles[0]
    if ($current -ne $script:lastTitle) {
        $script:lastTitle = $current
        $script:lastTitleAt = Get-Date
        $script:titleUsed = $false
        Write-Log "TITLE $current"
    }
}

function Take-Title {
    if (-not $script:lastTitle) { return '' }
    if (((Get-Date) - $script:lastTitleAt).TotalSeconds -gt 300) { return '' }
    if ($script:titleUsed) { return '' }
    $script:titleUsed = $true
    return $script:lastTitle
}

# ---------------------------------------------------------------- 后台下载
$script:jobs = @()
$script:done = 0

function Start-Job-For([string]$Url, [string]$FilePath, [string]$Label) {
    $work = Join-Path $StateDir ('w_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    New-Item -ItemType Directory -Force -Path $work | Out-Null
    $arguments = @('-NoProfile', '-File', $Worker, '-Out', $FilePath, '-Work', $work,
                   '-Parallel', "$Parallel", '-Referer', $Referer, '-LogFile', $LogFile, '-Manifest', $Url)
    $quoted = $arguments | ForEach-Object { if ($_ -match '\s') { '"' + ($_ -replace '"', '\"') + '"' } else { $_ } }
    $proc = Start-Process -FilePath 'pwsh' -ArgumentList $quoted -PassThru -WindowStyle Hidden
    $script:jobs = @($script:jobs) + @([pscustomobject]@{ Pid = $proc.Id; Out = $FilePath; Label = $Label })
    Write-Log "JOB $($proc.Id) $Label"
    Say "  开下: $Label"
}

function Update-Jobs {
    if ($script:jobs.Count -eq 0) { return }
    $keep = @()
    foreach ($job in $script:jobs) {
        if (Get-Process -Id $job.Pid -ErrorAction SilentlyContinue) { $keep += $job; continue }
        if (Test-Path $job.Out) {
            $mb = [math]::Round((Get-Item $job.Out).Length / 1MB, 1)
            $script:done++
            Ok "已存 $($job.Label)  ($mb MB)"
        } else {
            Bad "失败: $($job.Label)（看 state\run.log）"
        }
    }
    $script:jobs = $keep
}

# ---------------------------------------------------------------- 模式：自检
function Invoke-Doctor {
    Say ''
    Say '环境自检' 'Cyan'
    Say ('-' * 56) 'DarkGray'
    Say ("PowerShell   {0}" -f $PSVersionTable.PSVersion)
    $mitm = Find-MitmDump
    if ($mitm) { Say ("mitmdump     {0}" -f $mitm) } else { Say 'mitmdump     未安装（首次运行会自动装）' 'Yellow' }
    $ffmpeg = Get-Command ffmpeg -ErrorAction SilentlyContinue
    if ($ffmpeg) { Say ("ffmpeg       {0}（无损封装成 mp4）" -f $ffmpeg.Source) }
    else { Say 'ffmpeg       未安装（会退化为 .ts 原始拼接，mpv/VLC 也能播）' 'Yellow' }
    Say ("根证书       {0}" -f $(if (Test-CaTrusted) { '已信任' } else { '未安装（首次运行会装）' }))
    Say ("输出目录     {0}" -f $OutDir)
    Say ("临时状态     {0}" -f $StateDir)
    Say ''
}

# ---------------------------------------------------------------- 模式：清理
function Invoke-Clean {
    Say ''
    Say '清理' 'Cyan'
    if (Remove-Ca) { Ok '已从当前用户根证书存储移除 mitmproxy 证书' } else { Say '  根证书本来就没装' 'DarkGray' }
    if (Test-Path $ConfDir) {
        Remove-Item $ConfDir -Recurse -Force -ErrorAction SilentlyContinue
        Ok "已删除 $ConfDir（含根证书私钥）"
    }
    Restore-Proxy
    foreach ($file in @($Urls, $QueueFile, $PidFile)) {
        Remove-Item $file -Force -ErrorAction SilentlyContinue
    }
    Get-ChildItem $StateDir -Filter 'w_*' -Directory -ErrorAction SilentlyContinue |
        Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
    Ok '系统代理已还原，状态目录已清空'
    Say ''
}

# ---------------------------------------------------------------- 模式：停止
function Invoke-Stop {
    Say ''
    Stop-Proxy
    Restore-Proxy
    Ok '已停止抓取，系统代理已还原'

    # 还有没开始的？交给独立进程接着下完
    $running = @(Get-CimInstance Win32_Process -Filter "Name='pwsh.exe'" -ErrorAction SilentlyContinue |
                 Where-Object { $_.ProcessId -ne $PID -and $_.CommandLine -match 'worker\.ps1' })
    if ($running.Count -gt 0) {
        Warn "还有 $($running.Count) 个视频在下，它们不依赖代理，会自己下完"
    } elseif (Test-Path $QueueFile) {
        $existing = @(Get-ChildItem $OutDir -File -ErrorAction SilentlyContinue | ForEach-Object { $_.Name })
        $left = @()
        foreach ($line in (Get-Content -LiteralPath $QueueFile -Encoding UTF8)) {
            if (-not $line) { continue }
            $name = ($line -split "`t")[1]
            if ($name -and $existing -notcontains $name) { $left += $line }
        }
        if ($left.Count -gt 0) {
            $pendingFile = Join-Path $StateDir 'pending.txt'
            $left | Set-Content -LiteralPath $pendingFile -Encoding UTF8
            $arguments = @('-NoProfile', '-File', (Join-Path $Root 'start.ps1'),
                           '-RunQueue', $pendingFile, '-OutDir', $OutDir,
                           '-Parallel', "$Parallel", '-Referer', $Referer)
            $quoted = $arguments | ForEach-Object { if ($_ -match '\s') { '"' + $_ + '"' } else { $_ } }
            $proc = Start-Process pwsh -ArgumentList $quoted -PassThru -WindowStyle Hidden
            Warn "队列里还有 $($left.Count) 个没下，已转交后台进程补完（PID $($proc.Id)），可以关窗口"
        }
    }

    if (Test-Path $OutDir) {
        $files = @(Get-ChildItem $OutDir -Recurse -File | Where-Object { $_.Length -gt 200KB })
        if ($files.Count -gt 0) {
            Ok ("目录里现有 {0} 个文件, 共 {1} MB" -f $files.Count,
                [math]::Round((($files | Measure-Object Length -Sum).Sum) / 1MB, 1))
        }
    }
    Say ''
}

# ---------------------------------------------------------------- 模式：补下队列
function Invoke-RunQueue([string]$File) {
    Say ''
    Say "补下队列: $File" 'Cyan'
    $items = @(Get-Content -LiteralPath $File -Encoding UTF8 | Where-Object { $_ })
    $index = 0
    foreach ($line in $items) {
        $index++
        $parts = $line -split "`t"
        $url = $parts[0]
        $name = if ($parts.Count -gt 1) { $parts[1] } else { '' }
        if (-not $name) { $name = ConvertTo-SafeName (Split-Path -Leaf ($url -split '\?')[0]) }
        if (-not $name) { $name = 'video_{0}.mp4' -f (Get-Date -Format 'HHmmss') }
        $target = Join-Path $OutDir $name
        if (Test-Path $target) { Say "  [$index/$($items.Count)] 已存在，跳过 $name" 'DarkGray'; continue }

        Say "  [$index/$($items.Count)] $name"
        $work = Join-Path $StateDir ('w_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        try {
            & pwsh -NoProfile -File $Worker -Manifest $url -Out $target -Work $work `
                   -Parallel $Parallel -Referer $Referer -LogFile $LogFile | Out-Null
            if (Test-Path $target) {
                Ok ("已存 {0}  ({1} MB)" -f $name, [math]::Round((Get-Item $target).Length / 1MB, 1))
            }
        } catch {
            Bad "失败: $name -> $($_.Exception.Message)"
        }
    }
    Say ''
    Ok '队列处理完毕'
}

# ================================================================ 入口
if ($Clean)  { Invoke-Clean; return }
if ($Stop)   { Invoke-Stop; return }
if ($Doctor) { Invoke-Doctor; return }
if ($ListTitles) {
    Say ''
    Say '当前屏幕上「看起来是视频文件名」的窗口标题（播放器打开视频时应该能看到）：' 'Cyan'
    $raw = @([DtWin]::Titles() | Where-Object { $_ -match $script:mediaExt })
    if ($raw.Count -eq 0) {
        Say '  一个都没有。说明播放器的标题里没有文件名，只能退回用时间戳命名。' 'Yellow'
    } else {
        $raw | ForEach-Object { Say "  $_" 'White' }
    }
    Say ''
    Say '提示：如果这里看不到你刚打开的视频，本工具就取不到名字，会用 video_时间.mp4 命名。' 'DarkGray'
    Say ''
    return
}
if ($RunQueue) { Invoke-RunQueue $RunQueue; return }

# ---------------------------------------------------------------- 抓取
$script:Mitm = Find-MitmDump
if (-not $script:Mitm) { $script:Mitm = Install-MitmProxy }
if (-not $script:Mitm) { throw '缺少 mitmdump' }
if (-not (Test-Path $Worker)) { throw "缺少 $Worker" }
if (-not (Test-Path $Addon)) { throw "缺少 $Addon" }

$installedCert = Install-Ca
if ($installedCert) {
    Say ''
    Warn '已安装根证书。**请把客户端完全退出再重新打开**（浏览器内核只在启动时读证书）'
    Say ''
}

$previous = Save-Proxy
Set-Proxy $Port

Set-Content -LiteralPath $Urls -Value '' -Encoding UTF8
Set-Content -LiteralPath $QueueFile -Value '' -Encoding UTF8

$env:DT_URLS = $Urls
$env:DT_HOSTS = $Hosts

$errorLog = Join-Path $StateDir 'mitm.err'
$proc = $null
for ($attempt = 1; $attempt -le 3; $attempt++) {
    $proc = Start-Process -FilePath $script:Mitm `
        -ArgumentList @('-q', '-p', "$Port", '-s', $Addon, '--set', 'block_global=false') `
        -PassThru -WindowStyle Hidden -RedirectStandardError $errorLog
    Start-Sleep -Seconds 2
    if (-not $proc.HasExited) { break }
    if ($attempt -lt 3) { Warn "抓包进程第 $attempt 次启动失败，重试…"; Start-Sleep -Seconds 2 }
}
if (-not $proc -or $proc.HasExited) {
    Bad '抓包进程启动失败（端口被占用？）'
    Get-Content $errorLog -Tail 10 -ErrorAction SilentlyContinue | ForEach-Object { "      $_" }
    Restore-Proxy
    return
}
$proc.Id | Set-Content -LiteralPath $PidFile -Encoding ASCII

Write-Log "START port=$Port out=$OutDir"
Say ''
Say '  抓取已开始' 'Green'
Say ('  ' + ('-' * 52)) 'DarkGray'
Say ("  输出目录   {0}" -f $OutDir)
Say ("  代理端口   127.0.0.1:{0}" -f $Port)
Say ("  并发       {0} 个视频 / 每个 {1} 分片" -f $MaxWorkers, $Parallel)
Say ''
Say '  现在去客户端里，把目标视频逐个点开播放，看到画面就可以关掉，接着点下一个。' 'White'
Say '  单个视频会在后台自动下完并合成，这里会打印「已存 xxx.mp4」。' 'White'
Say '  全部点完：回到本窗口按 Ctrl+C，或另开窗口执行  start.cmd -Stop' 'White'
Say ''

$offset = 0
$seenStreams = @{}
$usedNames = @{}
$pending = @()
$script:done = 0
$deadline = if ($Minutes -gt 0) { (Get-Date).AddMinutes($Minutes) } else { [datetime]::MaxValue }

try {
    while ((Get-Date) -lt $deadline) {
        if ($proc.HasExited) { Bad '抓包进程退出了'; break }
        Start-Sleep -Seconds 2
        Update-Title
        Update-Jobs
        while ($script:jobs.Count -lt $MaxWorkers -and $pending.Count -gt 0) {
            $item = $pending[0]
            $pending = @($pending | Select-Object -Skip 1)
            Start-Job-For -Url $item.Url -FilePath $item.Out -Label $item.Label
        }

        $lines = @(Get-Content -LiteralPath $Urls -ErrorAction SilentlyContinue)
        if ($lines.Count -le $offset) { continue }
        Update-Title
        $new = $lines[$offset..($lines.Count - 1)]
        $offset = $lines.Count

        foreach ($line in $new) {
            if (-not $line -or $line.StartsWith('#')) { continue }
            $url = ($line -split "`t")[0].Trim()
            if ($url -notmatch '^https?://') { continue }

            $plain = ($url -split '\?')[0]
            $leaf = $plain.Split('/')[-1]
            if ($leaf -notmatch '\.(m3u8|mp4|mkv|flv|mov|m4v)$') { continue }

            # 同一路流只下一次
            $streamKey = if ($leaf -match '\.m3u8$') { $plain -replace '/[^/]+$' } else { $plain }
            if ($seenStreams.ContainsKey($streamKey)) { continue }
            $seenStreams[$streamKey] = $true

            $title = Take-Title
            $name = ConvertTo-SafeName $title
            if (-not $name) { $name = 'video_{0}.mp4' -f (Get-Date -Format 'yyyyMMdd_HHmmss') }
            if ($name -notmatch '\.[A-Za-z0-9]{2,5}$') { $name = "$name.mp4" }

            $target = Join-Path $OutDir $name
            $stem = [IO.Path]::GetFileNameWithoutExtension($name)
            $ext = [IO.Path]::GetExtension($name)
            if (-not $ext) { $ext = '.mp4' }
            $counter = 2
            while ((Test-Path $target) -or $usedNames.ContainsKey($target)) {
                $target = Join-Path $OutDir ('{0}_{1}{2}' -f $stem, $counter, $ext)
                $counter++
            }
            $usedNames[$target] = $true
            $finalName = [IO.Path]::GetFileName($target)

            Write-Log "MEDIA $finalName $url"
            Add-Content -LiteralPath $QueueFile -Value ("$url`t$finalName") -Encoding UTF8

            $item = [pscustomobject]@{ Url = $url; Out = $target; Label = $finalName }
            if ($script:jobs.Count -lt $MaxWorkers) {
                Start-Job-For -Url $item.Url -FilePath $item.Out -Label $item.Label
            } else {
                $pending = @($pending) + @($item)
                Say "  排队: $finalName（前面 $($pending.Count) 个）" 'DarkGray'
            }
        }
    }
} finally {
    foreach ($job in $script:jobs) {
        if ($job.Out) { }
    }
    if ($pending.Count -gt 0) {
        $pendingFile = Join-Path $StateDir 'pending.txt'
        $pending | ForEach-Object { "$($_.Url)`t$($_.Label)" } | Set-Content -LiteralPath $pendingFile -Encoding UTF8
        $arguments = @('-NoProfile', '-File', (Join-Path $Root 'start.ps1'), '-RunQueue', $pendingFile,
                       '-OutDir', $OutDir, '-Parallel', "$Parallel", '-Referer', $Referer)
        $quoted = $arguments | ForEach-Object { if ($_ -match '\s') { '"' + $_ + '"' } else { $_ } }
        $queued = Start-Process pwsh -ArgumentList $quoted -PassThru -WindowStyle Hidden
        Warn "还有 $($pending.Count) 个没开始，已转交后台补完（PID $($queued.Id)），可以关窗口"
    }
    if ($script:jobs.Count -gt 0) {
        Warn "还有 $($script:jobs.Count) 个视频在下，它们不依赖代理，会自己下完"
    }
    Stop-Proxy
    Restore-Proxy
    Write-Log 'STOP'
}

Say ''
if ($script:done -gt 0) {
    Ok ("本次完成 {0} 个文件 -> {1}" -f $script:done, $OutDir)
} else {
    Warn '没产出。排查顺序：'
    Say '    1) 抓的时候真的要「点开播放」，清单只在播放器初始化时请求一次' 'DarkGray'
    Say '    2) 装了根证书后，客户端必须重启过一次' 'DarkGray'
    Say '    3) 看 state\run.log 有没有记录到地址；一条都没有说明流量没走代理' 'DarkGray'
    Say '    4) 有些客户端不读系统代理，需要用它的内置代理设置指向 127.0.0.1:' + $Port 'DarkGray'
}
Say ''
