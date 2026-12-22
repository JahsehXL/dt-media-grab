<#
.SYNOPSIS
    单流下载器：给一条 HLS 清单，拉完所有分片并合成一个文件。

.DESCRIPTION
    由 start.ps1 以独立进程方式调用，也可以单独用：
        pwsh -File worker.ps1 -Manifest "<m3u8 地址>" -Out ".\a.mp4" -Work ".\state\w1"

    只用 .NET 自带能力下载（HttpClient），不依赖 curl；
    有 ffmpeg 就无损封装成 mp4，没有就按 .ts 原样拼接（mpv/VLC 都能播）。

.EXAMPLE
    pwsh -File worker.ps1 -ListFile .\state\list.txt -Out .\b.mp4 -Work .\state\w2
#>
[CmdletBinding()]
param(
    [string]$Manifest,
    [string]$ListFile,
    [Parameter(Mandatory = $true)][string]$Out,
    [Parameter(Mandatory = $true)][string]$Work,
    [int]$Parallel = 16,
    [string]$Referer = '',
    [string]$LogFile = ''
)

$ErrorActionPreference = 'Stop'

function Write-Log([string]$Message) {
    $line = '{0} {1}' -f (Get-Date -Format 'HH:mm:ss'), $Message
    Write-Host $line
    if ($LogFile) {
        try { Add-Content -LiteralPath $LogFile -Value $line -Encoding UTF8 } catch { }
    }
}

# ---------------------------------------------------------------- 下载内核
if (-not ('HlsDl' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.IO;
using System.Net;
using System.Net.Http;
using System.Text;
using System.Threading;
using System.Threading.Tasks;

public static class HlsDl
{
    static HttpClient Make(string referer, int connections)
    {
        var handler = new HttpClientHandler
        {
            UseProxy = false,                        // 绝不能走本机抓包代理，否则自己抓自己
            AutomaticDecompression = DecompressionMethods.GZip | DecompressionMethods.Deflate,
            MaxConnectionsPerServer = connections
        };
        var client = new HttpClient(handler) { Timeout = TimeSpan.FromSeconds(120) };
        client.DefaultRequestHeaders.TryAddWithoutValidation("User-Agent",
            "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 Chrome/120 Safari/537.36");
        if (!string.IsNullOrEmpty(referer))
            client.DefaultRequestHeaders.TryAddWithoutValidation("Referer", referer);
        return client;
    }

    /// 返回失败的下标，逗号分隔；空字符串表示全部成功
    public static string Grab(string[] urls, string[] files, int parallel, string referer)
    {
        var failed = new List<int>();
        var gate = new SemaphoreSlim(parallel, parallel);
        using (var client = Make(referer, Math.Max(parallel, 8)))
        {
            var tasks = new List<Task>(urls.Length);
            for (int i = 0; i < urls.Length; i++)
            {
                int index = i;
                gate.Wait();
                tasks.Add(Task.Run(async () =>
                {
                    try
                    {
                        using (var resp = await client.GetAsync(urls[index], HttpCompletionOption.ResponseHeadersRead))
                        {
                            if (!resp.IsSuccessStatusCode)
                            {
                                lock (failed) { failed.Add(index); }
                                return;
                            }
                            using (var src = await resp.Content.ReadAsStreamAsync())
                            using (var dst = new FileStream(files[index], FileMode.Create, FileAccess.Write, FileShare.None, 81920, true))
                            {
                                await src.CopyToAsync(dst);
                            }
                        }
                    }
                    catch { lock (failed) { failed.Add(index); } }
                    finally { gate.Release(); }
                }));
            }
            Task.WaitAll(tasks.ToArray());
        }
        failed.Sort();
        return string.Join(",", failed);
    }

    public static string Get(string url, string referer)
    {
        using (var client = Make(referer, 2))
            return client.GetStringAsync(url).GetAwaiter().GetResult();
    }

    public static void GetFile(string url, string path, string referer)
    {
        using (var client = Make(referer, 2))
        using (var resp = client.GetAsync(url, HttpCompletionOption.ResponseHeadersRead).GetAwaiter().GetResult())
        {
            resp.EnsureSuccessStatusCode();
            using (var src = resp.Content.ReadAsStreamAsync().GetAwaiter().GetResult())
            using (var dst = new FileStream(path, FileMode.Create, FileAccess.Write, FileShare.None))
                src.CopyTo(dst);
        }
    }

    /// 探测地址返回的是 HLS 清单还是直链媒体：
    /// 是清单 -> 返回清单文本；是直链媒体（如 video/mp4）-> 直接把响应体落盘到 savePath 并返回 null
    public static string GetPlaylistOrSave(string url, string referer, string savePath)
    {
        using (var client = Make(referer, 2))
        using (var resp = client.GetAsync(url, HttpCompletionOption.ResponseHeadersRead).GetAwaiter().GetResult())
        {
            resp.EnsureSuccessStatusCode();
            string ct = (resp.Content.Headers.ContentType != null && resp.Content.Headers.ContentType.MediaType != null)
                ? resp.Content.Headers.ContentType.MediaType.ToLowerInvariant() : "";
            using (var src = resp.Content.ReadAsStreamAsync().GetAwaiter().GetResult())
            {
                byte[] head = new byte[16];
                int n = 0, r;
                while (n < head.Length && (r = src.Read(head, n, head.Length - n)) > 0) n += r;

                // m3u8 可能带 UTF-8 BOM，跳过 BOM 再判断魔数
                int off = (n >= 3 && head[0] == 0xEF && head[1] == 0xBB && head[2] == 0xBF) ? 3 : 0;
                bool playlist = ct.Contains("mpegurl") || ct.Contains("m3u")
                    || (n - off >= 7 && head[off] == (byte)'#' && head[off + 1] == (byte)'E'
                        && head[off + 2] == (byte)'X' && head[off + 3] == (byte)'T'
                        && head[off + 4] == (byte)'M' && head[off + 5] == (byte)'3'
                        && head[off + 6] == (byte)'U');

                if (!playlist)
                {
                    using (var dst = new FileStream(savePath, FileMode.Create, FileAccess.Write, FileShare.None, 81920, true))
                    {
                        if (n > 0) dst.Write(head, 0, n);
                        src.CopyTo(dst);
                    }
                    return null;
                }

                using (var ms = new MemoryStream())
                {
                    if (n > 0) ms.Write(head, 0, n);
                    src.CopyTo(ms);
                    return Encoding.UTF8.GetString(ms.ToArray());
                }
            }
        }
    }
}
'@
}

# OSS 等对象存储的签名按原始百分号编码校验，裸字符要还原成编码形式
function ConvertTo-SignedUrl([string]$Url) {
    $Url.Replace('{', '%7B').Replace('}', '%7D').Replace(',', '%2C').Replace('|', '%7C')
}

# ---------------------------------------------------------------- 清单解析
function Resolve-Segments([string]$ManifestUrl, [int]$Depth = 0, [string]$Text = '') {
    if ($Depth -gt 3) { throw '主清单嵌套过深' }
    $text = $Text
    if (-not $text) { $text = [HlsDl]::Get($ManifestUrl, $Referer) }
    if (-not $text) { throw '清单内容为空' }
    $text = $text.TrimStart([char]0xFEFF)
    $preview = ($text.Substring(0, [Math]::Min(80, $text.Length)) -replace '\s', ' ')
    if ($text -notmatch '^\s*#EXTM3U') { throw "不是有效的 m3u8 清单（开头: $preview）" }

    $lines = $text -split "`r?`n"

    # 主清单：跟随第一条子清单（即最高码率）
    if ($text -match '#EXT-X-STREAM-INF') {
        for ($i = 0; $i -lt $lines.Count; $i++) {
            if ($lines[$i] -notmatch '#EXT-X-STREAM-INF') { continue }
            for ($j = $i + 1; $j -lt $lines.Count; $j++) {
                $candidate = $lines[$j].Trim()
                if (-not $candidate -or $candidate.StartsWith('#')) { continue }
                try { $child = [Uri]::new([Uri]$ManifestUrl, $candidate).AbsoluteUri }
                catch { throw "子清单地址无法解析: $candidate" }
                return Resolve-Segments $child ($Depth + 1)
            }
        }
    }

    $list = New-Object System.Collections.Generic.List[string]
    foreach ($line in $lines) {
        $item = $line.Trim()
        if (-not $item -or $item.StartsWith('#')) { continue }
        try { $abs = [Uri]::new([Uri]$ManifestUrl, $item).AbsoluteUri }
        catch { throw "分片地址无法解析: $item" }
        $list.Add($abs)
    }
    return $list.ToArray()
}

# ---------------------------------------------------------------- 合成
function Merge-Segments([string[]]$Files, [string]$Target) {
    $listFile = Join-Path $Work 'concat.txt'
    $builder = New-Object System.Text.StringBuilder
    foreach ($file in $Files) {
        [void]$builder.AppendLine("file '" + ($file -replace '\\', '/') + "'")
    }
    [IO.File]::WriteAllText($listFile, $builder.ToString(), (New-Object System.Text.UTF8Encoding $false))

    $ffmpeg = Get-Command ffmpeg -ErrorAction SilentlyContinue
    # ApplicationInfo 的 SourceLocation 是空的，必须用 .Source
    $ffmpegPath = if ($ffmpeg) { if ($ffmpeg.Source) { $ffmpeg.Source } else { $ffmpeg.Path } } else { $null }
    $targetDir = Split-Path -Parent $Target
    if ($targetDir) { New-Item -ItemType Directory -Force -Path $targetDir | Out-Null }

    if ($ffmpegPath) {
        # ffmpeg 会把进度写到 stderr，而 $ErrorActionPreference='Stop' 会把它当异常抛，
        # 这里必须临时放宽，否则整个进程会静默死掉
        $saved = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try {
            foreach ($extra in @(@('-bsf:a', 'aac_adtstoasc'), @())) {
                $arguments = @('-hide_banner', '-loglevel', 'error', '-y', '-f', 'concat', '-safe', '0',
                               '-i', $listFile, '-c', 'copy') + $extra + @($Target)
                $output = & $ffmpegPath @arguments 2>&1
                $code = $LASTEXITCODE
                if ($code -eq 0 -and (Test-Path $Target) -and (Get-Item $Target).Length -gt 0) {
                    $ErrorActionPreference = $saved
                    return $true
                }
                if ($output) { Write-Log ("ffmpeg: " + (($output | Out-String).Trim())) }
            }
        } catch {
            Write-Log "ffmpeg 异常: $($_.Exception.Message)"
        } finally {
            $ErrorActionPreference = $saved
        }
        Write-Log 'ffmpeg 封装失败，改用二进制拼接'
    }

    # 无 ffmpeg：直接把 TS 分片按顺序拼起来（mpv/VLC 可直接播）
    $stream = [IO.File]::Open($Target, [IO.FileMode]::Create, [IO.FileAccess]::Write)
    try {
        foreach ($file in $Files) {
            $bytes = [IO.File]::ReadAllBytes($file)
            $stream.Write($bytes, 0, $bytes.Length)
        }
    } finally { $stream.Dispose() }
    return $true
}

# ---------------------------------------------------------------- 主流程
trap {
    Write-Log "异常: $($_.Exception.Message)"
    exit 1
}
New-Item -ItemType Directory -Force -Path $Work | Out-Null
Write-Log "开始: $(Split-Path -Leaf $Out)"

# 1) 拿到分片地址表
if ($ListFile) {
    $segments = @()
    foreach ($line in (Get-Content -LiteralPath $ListFile -Encoding UTF8)) {
        if (-not $line) { continue }
        $parts = $line -split "`t"
        $url = if ($parts.Count -gt 1 -and $parts[0] -match '^\d+$') { $parts[1] } else { $parts[0] }
        if ($url -match '^https?://') { $segments += ConvertTo-SignedUrl $url.Trim() }
    }
    Write-Log "离线列表: $($segments.Count) 个分片"
} else {
    if (-not $Manifest) { throw '必须给 -Manifest 或 -ListFile' }
    $manifestUrl = ConvertTo-SignedUrl $Manifest
    $part = "$Out.part"
    $text = [HlsDl]::GetPlaylistOrSave($manifestUrl, $Referer, $part)
    if ($null -eq $text) {
        # 直链媒体（如新版钉钉播放器直接返回 video/mp4）：响应体已经整段落盘到 .part
        if (-not (Test-Path $part) -or (Get-Item $part).Length -lt 1024) { throw "直链下载失败或内容过小: $Out" }
        $targetParent = Split-Path -Parent $Out
        if ($targetParent) { New-Item -ItemType Directory -Force -Path $targetParent | Out-Null }
        Move-Item -LiteralPath $part -Destination $Out -Force
        $size = [math]::Round((Get-Item $Out).Length / 1MB, 1)
        Write-Log "直链媒体已直接下载: $Out ($size MB)"
        try { Remove-Item $Work -Recurse -Force -ErrorAction SilentlyContinue } catch { }
        [pscustomobject]@{ Ok = $true; Out = $Out; MB = $size; Segments = 0; Failed = 0 }
        return
    }
    $segments = @(Resolve-Segments -ManifestUrl $manifestUrl -Text $text)
    Write-Log "清单解析: $($segments.Count) 个分片"
}

if ($segments.Count -eq 0) { throw '没有解析到任何分片' }

$files = @()
for ($i = 0; $i -lt $segments.Count; $i++) {
    $files += Join-Path $Work ('seg{0:D5}.ts' -f $i)
}

# 2) 并发下载 + 三轮补下
$round = 0
$pending = @(0..($segments.Count - 1))
while ($pending.Count -gt 0 -and $round -lt 3) {
    $round++
    if ($round -gt 1) { Write-Log "第 $($round - 1) 轮补下 $($pending.Count) 个" }

    $urls = @($pending | ForEach-Object { $segments[$_] })
    $paths = @($pending | ForEach-Object { $files[$_] })
    $bad = [HlsDl]::Grab($urls, $paths, $Parallel, $Referer)

    $next = @()
    foreach ($index in $pending) {
        $file = $files[$index]
        $ok = (Test-Path $file) -and (Get-Item $file).Length -gt 1KB
        if ($ok) {
            # TS 分片必须以 0x47('G') 同步字节开头，能提前发现存了错误页
            $head = [IO.File]::OpenRead($file)
            try { $byte = $head.ReadByte() } finally { $head.Dispose() }
            if ($byte -ne 0x47 -and $file -match '\.ts$') { $ok = $false }
        }
        if (-not $ok) { $next += $index }
    }
    $pending = $next
    if ($pending.Count -gt 0 -and $round -lt 3) { Start-Sleep -Milliseconds 400 }
}

if ($pending.Count -gt 0) {
    Write-Log "仍失败 $($pending.Count) 个分片（成片里会对应几秒空档）"
}

# 3) 合成
$order = @()
for ($i = 0; $i -lt $segments.Count; $i++) {
    if (Test-Path $files[$i]) { $order += $files[$i] }
}
if ($order.Count -eq 0) { throw '一个分片都没下下来' }

Merge-Segments -Files $order -Target $Out | Out-Null

if (-not (Test-Path $Out)) { throw '合成失败' }
$size = [math]::Round((Get-Item $Out).Length / 1MB, 1)
Write-Log "完成: $Out ($size MB)"

# 4) 清掉分片目录，省磁盘
try { Remove-Item $Work -Recurse -Force -ErrorAction SilentlyContinue } catch { }

[pscustomobject]@{
    Ok       = $true
    Out      = $Out
    MB       = $size
    Segments = $segments.Count
    Failed   = $pending.Count
}


