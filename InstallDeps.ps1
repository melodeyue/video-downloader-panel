#Requires -Version 5.1
<#
  依赖安装助手
  把 yt-dlp.exe / ffmpeg.exe / deno.exe 下载到本脚本所在目录（也就是面板所在目录）。
  用法：
    安装依赖.bat            交互式，逐项询问
    安装依赖.bat -All       全自动，不再询问
    安装依赖.bat -Only ffmpeg   只装指定的一项（ytdlp / ffmpeg / deno）
#>

param(
    [switch]$All,
    [string]$Only
)

$ErrorActionPreference = 'Stop'
try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch {}

$SCRIPT_DIR = Split-Path -Parent $MyInvocation.MyCommand.Path
if (-not $SCRIPT_DIR) { $SCRIPT_DIR = (Get-Location).Path }
Set-Location -LiteralPath $SCRIPT_DIR

# ---------- 依赖清单 ----------
$DEPS = @(
    [pscustomobject]@{
        Key      = 'ytdlp'
        File     = 'yt-dlp.exe'
        Title    = 'yt-dlp      下载引擎（必需）'
        Note     = '真正去网上抓视频的程序，缺了完全不能用。约 25 MB'
        Url      = 'https://github.com/yt-dlp/yt-dlp/releases/latest/download/yt-dlp.exe'
        Official = 'https://github.com/yt-dlp/yt-dlp/releases/latest'
        Kind     = 'single'
    }
    [pscustomobject]@{
        Key      = 'ffmpeg'
        File     = 'ffmpeg.exe'
        Title    = 'ffmpeg      音视频合成（必需）'
        Note     = '把画面和声音合成一个文件，缺了下载不出成品。约 100 MB，最慢的一项'
        Url      = 'https://www.gyan.dev/ffmpeg/builds/ffmpeg-release-essentials.zip'
        Official = 'https://www.gyan.dev/ffmpeg/builds/'
        Kind     = 'zip'
        Pattern  = 'ffmpeg.exe'
    }
    [pscustomobject]@{
        Key      = 'deno'
        File     = 'deno.exe'
        Title    = 'deno        验证码解析（强烈建议）'
        Note     = '帮 YouTube 的验证题解密，缺了通常只能下到低画质。约 40 MB'
        Url      = 'https://github.com/denoland/deno/releases/latest/download/deno-x86_64-pc-windows-msvc.zip'
        Official = 'https://github.com/denoland/deno/releases/latest'
        Kind     = 'zip'
        Pattern  = 'deno.exe'
    }
)

function Write-Line($text = '') { Write-Host $text }
function Write-Head($text) { Write-Host ''; Write-Host "  $text" -ForegroundColor Cyan; Write-Host ('  ' + ('-' * 62)) -ForegroundColor DarkGray }

# ---------- 代理探测 ----------
# 国内直连 GitHub 常常只有几十 KB/s，走本地加速工具能快一个数量级以上。
# 这里自动扫常见端口，找到就用，找不到就直连。
$PROXY_PORTS = @(7897, 7890, 10809, 10808, 1080, 2080, 7891, 33210, 8868, 20171)
$PROXY = $null

function Find-Proxy {
    foreach ($port in $PROXY_PORTS) {
        $ok = $false
        try {
            $client = New-Object System.Net.Sockets.TcpClient
            $async = $client.BeginConnect('127.0.0.1', $port, $null, $null)
            if ($async.AsyncWaitHandle.WaitOne(250) -and $client.Connected) { $ok = $true }
            $client.Close()
        }
        catch {}
        if ($ok) { return "http://127.0.0.1:$port" }
    }
    return $null
}

# ---------- 下载 ----------
function Invoke-CurlDownload {
    param([string]$Url, [string]$OutFile, [string]$Proxy)

    $proxyArg = @()
    if ($Proxy) { $proxyArg = @('-x', $Proxy) }

    # --tlsv1.2：Windows 自带 curl 用的 schannel 在部分线路（尤其走代理时）
    # 对 TLS 1.3 握手会直接失败，锁定 1.2 最稳。
    # --speed-limit/--speed-time：连续 60 秒低于 2KB/s 就放弃，避免无限挂着。
    & curl.exe -L --fail $proxyArg --tlsv1.2 --retry 2 --retry-delay 2 `
        --connect-timeout 20 --max-time 3600 `
        --speed-limit 2048 --speed-time 60 `
        -# -o $OutFile $Url
    return $LASTEXITCODE
}

function Invoke-Download {
    param([string]$Url, [string]$OutFile, [string]$Label)

    # 线路顺序：有代理就先走代理（快），不行再直连兜底
    $routes = @()
    if ($PROXY) { $routes += @{ Name = "加速通道 $PROXY"; Proxy = $PROXY } }
    $routes += @{ Name = '直连'; Proxy = $null }

    $hasCurl = [bool](Get-Command curl.exe -ErrorAction SilentlyContinue)
    $lastError = '未知错误'

    foreach ($route in $routes) {
        if (Test-Path -LiteralPath $OutFile) { Remove-Item -LiteralPath $OutFile -Force -ErrorAction SilentlyContinue }
        Write-Host "  正在下载（$($route.Name)）$Label ..." -ForegroundColor Yellow

        try {
            if ($hasCurl) {
                $code = Invoke-CurlDownload -Url $Url -OutFile $OutFile -Proxy $route.Proxy
                if ($code -ne 0) { throw "curl 错误码 $code" }
            }
            else {
                $old = $ProgressPreference
                $ProgressPreference = 'Continue'
                try {
                    $params = @{ Uri = $Url; OutFile = $OutFile; UseBasicParsing = $true; TimeoutSec = 3600 }
                    if ($route.Proxy) { $params.Proxy = $route.Proxy }
                    Invoke-WebRequest @params
                }
                finally { $ProgressPreference = $old }
            }
        }
        catch {
            $lastError = $_.Exception.Message
            Write-Host "  这条线路没成功：$lastError" -ForegroundColor DarkYellow
            continue
        }

        if (-not (Test-Path -LiteralPath $OutFile)) { $lastError = '文件没有落盘'; continue }
        $len = (Get-Item -LiteralPath $OutFile).Length
        if ($len -lt 1024 -or ($Url -match '\.exe$' -and $len -lt 1MB)) {
            $lastError = "文件异常，只有 $len 字节"
            Remove-Item -LiteralPath $OutFile -Force -ErrorAction SilentlyContinue
            continue
        }
        return
    }

    throw $lastError
}

function Install-One {
    param($Dep)

    $dest = Join-Path $SCRIPT_DIR $Dep.File
    if ((Test-Path -LiteralPath $dest) -and (Get-Item -LiteralPath $dest).Length -gt 1024) {
        Write-Host "  已存在，跳过：$($Dep.File)" -ForegroundColor DarkGray
        return $true
    }

    $stamp = [guid]::NewGuid().ToString('N').Substring(0, 6)
    $tmpDir = Join-Path $env:TEMP "dlpanel_$stamp"
    New-Item -ItemType Directory -Path $tmpDir -Force | Out-Null

    try {
        if ($Dep.Kind -eq 'single') {
            Invoke-Download -Url $Dep.Url -OutFile $dest -Label $Dep.File
        }
        else {
            $zip = Join-Path $tmpDir 'pkg.zip'
            Invoke-Download -Url $Dep.Url -OutFile $zip -Label "$($Dep.File) 安装包"

            Write-Host '  正在解压 ...' -ForegroundColor Yellow
            Expand-Archive -LiteralPath $zip -DestinationPath $tmpDir -Force

            $found = Get-ChildItem -LiteralPath $tmpDir -Recurse -Filter $Dep.Pattern -File |
                     Where-Object { $_.FullName -ne $zip } |
                     Sort-Object Length -Descending | Select-Object -First 1
            if (-not $found) { throw "压缩包里没找到 $($Dep.Pattern)" }
            Copy-Item -LiteralPath $found.FullName -Destination $dest -Force
        }

        $size = [math]::Round((Get-Item -LiteralPath $dest).Length / 1MB, 1)
        Write-Host "  完成：$($Dep.File)  ($size MB)" -ForegroundColor Green
        return $true
    }
    catch {
        Write-Host "  失败：$($_.Exception.Message)" -ForegroundColor Red
        Write-Host "  可以手动下载：$($Dep.Official)" -ForegroundColor DarkYellow
        if (Test-Path -LiteralPath $dest) { Remove-Item -LiteralPath $dest -Force -ErrorAction SilentlyContinue }
        return $false
    }
    finally {
        Remove-Item -LiteralPath $tmpDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# ---------- 自检 ----------
function Test-Installed {
    param($Dep)
    $f = Join-Path $SCRIPT_DIR $Dep.File
    if (-not (Test-Path -LiteralPath $f)) { return $false }
    if ((Get-Item -LiteralPath $f).Length -lt 1024) { return $false }
    try {
        switch ($Dep.Key) {
            'ytdlp'  { & $f --version 2>&1 | Out-Null }
            'ffmpeg' { & $f -version 2>&1 | Out-Null }
            'deno'   { & $f --version 2>&1 | Out-Null }
        }
        return ($LASTEXITCODE -eq 0)
    }
    catch { return $false }
}

# ---------- 主流程 ----------
Write-Line
Write-Host '  视频下载面板 · 依赖安装助手' -ForegroundColor White
Write-Line ('  ' + ('=' * 62)) -ForegroundColor DarkGray
Write-Host "  安装目录：$SCRIPT_DIR" -ForegroundColor DarkGray

$PROXY = Find-Proxy
if ($PROXY) {
    Write-Host "  已检测到加速通道：$PROXY（下载会走它，速度更快）" -ForegroundColor Green
}
else {
    Write-Host '  未检测到本地加速通道，将直连 GitHub —— 可能很慢' -ForegroundColor Yellow
    Write-Host '  建议先打开你的加速工具，再运行本脚本' -ForegroundColor Yellow
}

Write-Head '需要三个文件，清单如下'

$i = 0
foreach ($d in $DEPS) {
    $i++
    $state = if (Test-Installed $d) { '已就绪' } else { '缺失' }
    $color = if ($state -eq '已就绪') { 'Green' } else { 'Yellow' }
    Write-Host ("  [$i] " + $d.Title) -ForegroundColor $color
    Write-Host ("      $($d.Note)") -ForegroundColor DarkGray
    Write-Host ("      状态：$state") -ForegroundColor $color
    Write-Host ("      官方地址：$($d.Official)") -ForegroundColor DarkGray
}

$todo = @($DEPS | Where-Object { -not (Test-Installed $_) })

if ($Only) {
    $todo = @($DEPS | Where-Object { $_.Key -eq $Only })
    if ($todo.Count -eq 0) { Write-Host "`n  没有名为 $Only 的依赖，可选：ytdlp / ffmpeg / deno" -ForegroundColor Red; exit 1 }
}

if ($todo.Count -eq 0) {
    Write-Head '全部就绪'
    Write-Host '  三个依赖都在，可以直接双击「启动下载面板.bat」了。' -ForegroundColor Green
    Write-Line
    exit 0
}

Write-Line
Write-Host ('  缺少 ' + $todo.Count + ' 项。') -ForegroundColor Yellow
Write-Host '  按 Y 由本脚本自动下载安装（约 150 MB，视网速几分钟）' -ForegroundColor White
Write-Host '  按 N 只看地址，自己去官网下载，下好后放进这个文件夹' -ForegroundColor White
Write-Line

if ($All) {
    $answer = 'Y'
    Write-Host '  已指定 -All，直接开始自动安装。' -ForegroundColor Cyan
}
else {
    $answer = Read-Host '  是否自动下载？(Y/N)'
}

if ($answer -notmatch '^[Yy]') {
    Write-Head '手动下载清单'
    foreach ($d in $todo) {
        Write-Host ("  -> $($d.File)") -ForegroundColor White
        Write-Host ("     直接下载：$($d.Url)") -ForegroundColor DarkCyan
        Write-Host ("     官方页面：$($d.Official)") -ForegroundColor DarkGray
        Write-Host ''
    }
    Write-Host '  下载完把文件放进：' -NoNewline -ForegroundColor Yellow
    Write-Host $SCRIPT_DIR -ForegroundColor White
    Write-Host '  注意 ffmpeg 的压缩包解压后要取里面的 bin\ffmpeg.exe，只放这一个文件。' -ForegroundColor DarkGray
    Write-Line
    exit 0
}

Write-Head '开始安装'
$ok = 0
$fail = 0
foreach ($d in $todo) {
    if (Install-One $d) { $ok++ } else { $fail++ }
}

Write-Head '安装结果'
$missing = 0
foreach ($d in $DEPS) {
    $okNow = Test-Installed $d
    if ($okNow) {
        Write-Host ("  [ OK ] $($d.File)") -ForegroundColor Green
    }
    else {
        $missing++
        $wasTried = ($todo -contains $d)
        $tag = if ($wasTried) { '失败' } else { '未安装' }
        Write-Host ("  [ -- ] $($d.File)  （$tag）") -ForegroundColor Red
    }
}

Write-Line
if ($missing -eq 0) {
    Write-Host '  三个依赖全部就绪，双击「启动下载面板.bat」即可使用。' -ForegroundColor Green
}
elseif ($fail -eq 0) {
    Write-Host "  本次安装完成。仍有 $missing 项未安装，可用 -Only 参数单独补装。" -ForegroundColor Yellow
}
else {
    Write-Host '  有项目没装上。国内网络访问 GitHub 常常不稳，' -ForegroundColor Yellow
    Write-Host '  确认加速工具已开启后重跑一次本脚本，或按上面的地址手动下载。' -ForegroundColor Yellow
}
Write-Line
if (-not $All) { Read-Host '  按回车关闭' | Out-Null }
