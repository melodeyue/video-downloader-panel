#Requires -Version 5.1
<#
  视频下载面板
  双击 启动下载面板.bat 即可运行
  支持多任务并发下载
#>

# ---------- 确保在 STA 模式下运行（WinForms 需要） ----------
if ([Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') {
    try {
        Start-Process powershell -ArgumentList @(
            '-NoProfile', '-Sta', '-ExecutionPolicy', 'Bypass',
            '-File', ('"{0}"' -f $PSCommandPath)
        ) | Out-Null
    } catch {
        [System.Windows.Forms.MessageBox]::Show('无法以图形模式启动。', '下载面板')
    }
    return
}

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

# 用一段编译代码启动子进程并接收输出：全程只在线程安全队列里传文字，
# 后台线程不碰 PowerShell 变量和界面，避免下载时闪退。
if (-not ('DownloaderOutHook' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Diagnostics;
using System.Collections.Concurrent;
public static class DownloaderOutHook {
    public static ConcurrentQueue<string> Q;
    public static Process Start(string exe, string args, string workdir) {
        ProcessStartInfo psi = new ProcessStartInfo();
        psi.FileName = exe;
        psi.Arguments = args;
        psi.WorkingDirectory = workdir;
        psi.UseShellExecute = false;
        psi.RedirectStandardOutput = true;
        psi.RedirectStandardError = true;
        psi.CreateNoWindow = true;
        Process p = new Process();
        p.StartInfo = psi;
        p.OutputDataReceived += delegate(object s, DataReceivedEventArgs e) {
            if (e.Data != null && Q != null) Q.Enqueue(e.Data);
        };
        p.ErrorDataReceived += delegate(object s, DataReceivedEventArgs e) {
            if (e.Data != null && Q != null) Q.Enqueue(e.Data);
        };
        p.Start();
        p.BeginOutputReadLine();
        p.BeginErrorReadLine();
        return p;
    }
}
'@
}

# ---------- 路径 ----------
$SCRIPT_DIR = Split-Path -Parent $MyInvocation.MyCommand.Path
if (-not $SCRIPT_DIR) { $SCRIPT_DIR = (Get-Location).Path }
$YTDLP    = Join-Path $SCRIPT_DIR 'yt-dlp.exe'
$COOKIES  = Join-Path $SCRIPT_DIR 'cookies.txt'
$DOWNLOADS= Join-Path $SCRIPT_DIR 'downloads'
$LOGDIR   = Join-Path $SCRIPT_DIR 'logs'
$TRACE    = Join-Path $LOGDIR 'trace.log'
# ===== 网络加速通道（会自动找出正在用的那个端口，一般不用改）=====
# 程序启动和每次点下载时，都会自己检查通道能不能用：能用就用，不能用就自动直连。
# 所以以后换加速软件、换端口，都不用回来改这里。
# 如果要固定只用某个端口，把下面 $PROXY_PORTS 改成只有一个数字，比如 @(7897)
$PROXY_HOST  = '127.0.0.1'
$PROXY_PORTS = @(7897, 7890, 10809, 10808, 1080, 2080, 7891, 33210, 8868, 20171)
# 工作方式：auto 自动检测（推荐）/ direct 一直直连
$PROXY_FORCE = 'auto'

function Ensure-Dirs {
    if (-not (Test-Path $DOWNLOADS)) { New-Item -ItemType Directory -Path $DOWNLOADS | Out-Null }
    if (-not (Test-Path $LOGDIR))    { New-Item -ItemType Directory -Path $LOGDIR | Out-Null }
}
Ensure-Dirs

function Write-Trace([string]$msg) {
    try {
        $ts = Get-Date -Format 'HH:mm:ss'
        Add-Content -Path $TRACE -Value ("{0} {1}" -f $ts, $msg) -Encoding UTF8
    } catch { }
}

Write-Trace ('ps1 启动 PID={0}' -f $PID)
Write-Trace ('PSVersion={0}' -f $PSVersionTable.PSVersion.ToString())

# ---------- 全局状态 ----------
$script:logQueue    = [System.Collections.Concurrent.ConcurrentQueue[string]]::new()
$script:urlQueue    = [System.Collections.Generic.Queue[string]]::new()
$script:running     = [System.Collections.Generic.List[object]]::new()
$script:totalUrls   = 0
$script:doneCount   = 0
$script:failCount   = 0
$script:busy        = $false
$script:cancelReq   = $false
$script:nextMode    = 'HD'
[DownloaderOutHook]::Q = $script:logQueue

# ---------- 工具函数 ----------
function Quote-Arg([string]$a) {
    if ($a -match '[\s"]') { return '"' + ($a -replace '"', '\"') + '"' }
    return $a
}

function Set-Status([string]$text, [string]$color = 'Black') {
    try {
        $lblStatus.Text = $text
        $lblStatus.ForeColor = [System.Drawing.Color]::FromName($color)
    } catch { }
}

function Write-Log([string]$text, [string]$color = 'Black') {
    $tag = ''
    switch ($color) {
        'Red'       { $tag = '[ERR] ' }
        'DarkGreen' { $tag = '[OK] ' }
        'Gray'      { $tag = '[INFO] ' }
    }
    $script:logQueue.Enqueue(($tag + $text))
}

function Drain-LogQueue {
    $line = $null
    $n = 0
    while ($n -lt 400 -and $script:logQueue.TryDequeue([ref]$line)) {
        if ([string]::IsNullOrEmpty($line)) { continue }
        $color = 'Black'
        if ($line.StartsWith('[ERR] '))     { $color = 'Red';       $line = $line.Substring(6) }
        elseif ($line.StartsWith('[OK] '))  { $color = 'DarkGreen'; $line = $line.Substring(5) }
        elseif ($line.StartsWith('[INFO] ')){ $color = 'Gray';      $line = $line.Substring(7) }
        try {
            $txtLog.SelectionStart = $txtLog.TextLength
            $txtLog.SelectionLength = 0
            $txtLog.SelectionColor = [System.Drawing.Color]::FromName($color)
            $txtLog.AppendText($line + "`r`n")
            $txtLog.ScrollToCaret()
        } catch { }
        $n++
    }
}

# 检查某个端口是不是连得上（加速软件开着的话，它的端口是通的）
function Test-PortAlive([string]$targetHost, [int]$port) {
    $c = $null
    try {
        $c = New-Object System.Net.Sockets.TcpClient
        $iar = $c.BeginConnect($targetHost, $port, $null, $null)
        $ok = $iar.AsyncWaitHandle.WaitOne(300, $false)
        if ($ok) { $c.EndConnect($iar) }
        return $ok
    } catch {
        return $false
    } finally {
        if ($c) { $c.Close() }
    }
}

# 找出当前能用的加速通道；找不到就返回空，表示这次直连
function Find-ActiveProxy {
    if ($PROXY_FORCE -eq 'direct') { return '' }
    foreach ($p in $PROXY_PORTS) {
        if (Test-PortAlive $PROXY_HOST $p) {
            return ("http://{0}:{1}" -f $PROXY_HOST, $p)
        }
    }
    return ''
}

# 把通道状态显示到面板上
function Refresh-ProxyStatus {
    $proxy = Find-ActiveProxy
    if ($PROXY_FORCE -eq 'direct') {
        $lblProxyStatus.Text = '直连模式'
        $lblProxyStatus.ForeColor = $cSub
    } elseif ($proxy) {
        $lblProxyStatus.Text = '● 已连通'
        $lblProxyStatus.ForeColor = [System.Drawing.Color]::FromArgb(34, 160, 122)
    } else {
        $lblProxyStatus.Text = '● 未开启'
        $lblProxyStatus.ForeColor = [System.Drawing.Color]::FromArgb(190, 60, 60)
    }
    return $proxy
}

# 静默检查下载工具更新，避免旧版本认不出新画质、悄悄掉清晰度。
# 没开加速通道时跳过；失败也完全不提示，不打扰用户。
function Check-Update {
    $proxy = Find-ActiveProxy
    if (-not $proxy) { return }
    try {
        $argList = @('-U', '--no-warnings', '--proxy', $proxy)
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $YTDLP
        $psi.Arguments = ($argList -join ' ')
        $psi.WorkingDirectory = $SCRIPT_DIR
        $psi.UseShellExecute = $false
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.CreateNoWindow = $true
        $p = New-Object System.Diagnostics.Process
        $p.StartInfo = $psi
        if (-not $p.Start()) { return }
        $outTask = $p.StandardOutput.ReadToEndAsync()
        $errTask = $p.StandardError.ReadToEndAsync()
        if (-not $p.WaitForExit(5000)) {
            try { $p.Kill() } catch { }
            return
        }
        $all = $outTask.Result + $errTask.Result
        if ($all -match 'Updated yt-dlp') {
            Write-Log '下载工具已自动更新到最新版' 'DarkGreen'
        }
    } catch { }
}

function Test-Prereq {
    if (-not (Test-Path $YTDLP)) {
        Write-Log ('找不到下载工具：' + $YTDLP) 'Red'
        return $false
    }
    if (-not (Test-Path $COOKIES)) {
        Write-Log ('找不到登录信息文件：' + $COOKIES + '，请点“从剪贴板更新 Cookie”') 'Red'
    }
    return $true
}

# 启动一个下载任务，成功返回进程对象，失败返回 $null
function Start-Download([string]$url, [string]$mode) {
    if (-not (Test-Prereq)) { return $null }

    $argList = @('--no-warnings', '--no-mtime', '--no-playlist')
    $proxy = Find-ActiveProxy
    if ($proxy) {
        $argList += @('--proxy', $proxy)
    } elseif ($PROXY_FORCE -ne 'direct') {
        Write-Log '没检测到正在运行的加速软件，这次改用直连；如果下载不了，请把加速软件打开' 'Gray'
    }
    if ($mode -eq 'HD') {
        $argList += @(
            '-f', 'bestvideo[vcodec^=av01]+bestaudio/bestvideo[vcodec^=vp9]+bestaudio/bestvideo+bestaudio/best',
            '--remux-video', 'mkv',
            '-o', 'downloads\%(title)s [%(id)s].%(ext)s',
            '--write-subs', '--write-auto-subs', '--sub-lang', 'zh,en', '--sub-format', 'srt'
        )
    } else {
        $argList += @(
            '-f', 'bv*[height<=1024]+ba/b[height<=1024]',
            '-o', 'downloads\%(title)s.%(ext)s',
            '--merge-output-format', 'mp4',
            '--write-subs', '--write-auto-subs', '--sub-langs', 'zh-Hans', '--sub-format', 'srt'
        )
    }
    if (Test-Path $COOKIES) { $argList += @('--cookies', $COOKIES) }
    $argList += $url

    $cmdLine = ($argList | ForEach-Object { Quote-Arg $_ }) -join ' '
    Write-Trace ('Invoke-YtDlp 进入 Mode={0} URL={1}' -f $mode, $url)
    Write-Trace ('ProcessStartInfo 参数: ' + $cmdLine)
    Write-Log (('开始下载（{0}）：{1}' -f $mode, $url)) 'Gray'

    try {
        $proc = [DownloaderOutHook]::Start($YTDLP, $cmdLine, $SCRIPT_DIR)
        if (-not $proc) { Write-Log '无法启动下载程序' 'Red'; return $null }
        Write-Trace ('Start() 成功, PID={0}' -f $proc.Id)
        return $proc
    } catch {
        Write-Log ('启动失败：' + $_.Exception.Message) 'Red'
        return $null
    }
}

function Kill-ProcessTree([int]$pidToKill) {
    try {
        Write-Trace ('终止进程树 PID={0}' -f $pidToKill)
        & taskkill /PID $pidToKill /T /F 2>$null | Out-Null
    } catch { }
}

# 把队列里的任务补满到并发上限
function Pump-Queue {
    if ($script:cancelReq) { return }
    $limit = $cmbConcurrent.SelectedIndex + 1
    if ($limit -lt 1) { $limit = 1 }
    if ($limit -gt 6) { $limit = 6 }
    while ($script:running.Count -lt $limit -and $script:urlQueue.Count -gt 0) {
        $u = $script:urlQueue.Dequeue()
        $proc = Start-Download $u $script:nextMode
        if ($proc) {
            $script:running.Add(@{ Proc = $proc; Url = $u })
        } else {
            $script:doneCount++
            $script:failCount++
        }
    }
}

# 「从浏览器更新」已移除：新版 Chrome 的登录信息用"应用绑定加密"，
# yt-dlp 在 Windows 上读不出来（连文件都被 Chrome 锁住），做个按钮只会骗人。
# 统一改用下面的「从剪贴板更新」。

function Update-CookiesFromClipboard {
    $text = Get-Clipboard -Raw
    if ([string]::IsNullOrWhiteSpace($text)) {
        Write-Log '剪贴板是空的，请先复制 Cookie 内容再点这个按钮' 'Red'
        return
    }
    if (Test-Path $COOKIES) {
        $bak = $COOKIES + '.bak'
        try {
            Copy-Item -LiteralPath $COOKIES -Destination $bak -Force
            Write-Log ('旧文件已备份为 ' + [System.IO.Path]::GetFileName($bak)) 'Gray'
        } catch {
            Write-Log ('备份失败，已取消写入：' + $_.Exception.Message) 'Red'
            return
        }
    }
    try {
        $enc = New-Object System.Text.UTF8Encoding($false)
        [System.IO.File]::WriteAllText($COOKIES, $text, $enc)
        $size = (Get-Item $COOKIES).Length
        Write-Log ('Cookie 文件已从剪贴板更新（' + $size + ' 字节）') 'DarkGreen'
        Set-Status ('Cookie 已更新于 ' + (Get-Date -Format 'HH:mm:ss')) 'DarkGreen'
        Write-Trace ('从剪贴板写入 cookies.txt, ' + $size + ' 字节')
    } catch {
        Write-Log ('写入失败：' + $_.Exception.Message) 'Red'
    }
}

# ================= GUI =================
# 清爽明亮的配色
$cBg       = [System.Drawing.Color]::FromArgb(243, 246, 251)
$cCard     = [System.Drawing.Color]::White
$cInk      = [System.Drawing.Color]::FromArgb(28, 39, 58)
$cSub      = [System.Drawing.Color]::FromArgb(111, 125, 145)
$cPrimary  = [System.Drawing.Color]::FromArgb(49, 103, 227)
$cMint     = [System.Drawing.Color]::FromArgb(34, 160, 122)
$cLine     = [System.Drawing.Color]::FromArgb(228, 233, 241)
$fontUI    = New-Object System.Drawing.Font('Microsoft YaHei UI', 10)
$fontSmall = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
$fontLog   = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)

# 给卡片和按钮做圆角，只使用系统自带的绘图能力
function Set-RoundedRegion($control, [int]$radius) {
    try {
        $w = $control.Width; $h = $control.Height
        if ($w -lt 2 -or $h -lt 2) { return }
        $d = $radius * 2
        $path = New-Object System.Drawing.Drawing2D.GraphicsPath
        $path.AddArc(0, 0, $d, $d, 180, 90)
        $path.AddArc($w - $d, 0, $d, $d, 270, 90)
        $path.AddArc($w - $d, $h - $d, $d, $d, 0, 90)
        $path.AddArc(0, $h - $d, $d, $d, 90, 90)
        $path.CloseFigure()
        $control.Region = New-Object System.Drawing.Region($path)
        $path.Dispose()
    } catch { }
}

function New-Card([int]$x, [int]$y, [int]$w, [int]$h) {
    $card = New-Object System.Windows.Forms.Panel
    $card.Location = New-Object System.Drawing.Point($x, $y)
    $card.Size = New-Object System.Drawing.Size($w, $h)
    $card.BackColor = $cCard
    Set-RoundedRegion $card 12
    $form.Controls.Add($card)
    return $card
}

function New-StyledButton([string]$text, [int]$x, [int]$y, [int]$w, [int]$h,
                          [System.Drawing.Color]$bg, [System.Drawing.Color]$fg,
                          [System.Drawing.Color]$hover, [System.Windows.Forms.Form]$owner) {
    $btn = New-Object System.Windows.Forms.Button
    $btn.Text = $text
    $btn.Location = New-Object System.Drawing.Point($x, $y)
    $btn.Size = New-Object System.Drawing.Size($w, $h)
    $btn.BackColor = $bg
    $btn.ForeColor = $fg
    $btn.Font = $fontUI
    $btn.FlatStyle = 'Flat'
    $btn.FlatAppearance.BorderSize = 0
    $btn.Cursor = [System.Windows.Forms.Cursors]::Hand
    Set-RoundedRegion $btn 10
    $normal = $bg
    $btn.add_MouseEnter({ param($s, $e) try { if ($s.Enabled) { $s.BackColor = $hover } } catch {} }.GetNewClosure())
    $btn.add_MouseLeave({ param($s, $e) try { $s.BackColor = $normal } catch {} }.GetNewClosure())
    $owner.Controls.Add($btn)
    return $btn
}

$form = New-Object System.Windows.Forms.Form
$form.Text = '视频下载面板'
$form.ClientSize = New-Object System.Drawing.Size(860, 720)
$form.StartPosition = 'CenterScreen'
$form.BackColor = $cBg
$form.Font = $fontUI
$form.FormBorderStyle = 'FixedSingle'
$form.MaximizeBox = $false

# 顶部渐变标题区
$header = New-Object System.Windows.Forms.Panel
$header.Dock = 'Top'
$header.Height = 100
$header.BackColor = $cPrimary
$header.Add_Paint({
    param($s, $e)
    try {
        $brush = New-Object System.Drawing.Drawing2D.LinearGradientBrush(
            $s.ClientRectangle,
            [System.Drawing.Color]::FromArgb(43, 91, 214),
            [System.Drawing.Color]::FromArgb(82, 137, 241), 0)
        $e.Graphics.FillRectangle($brush, $s.ClientRectangle)
        $brush.Dispose()
        $glow = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(20, 255, 255, 255))
        $e.Graphics.FillEllipse($glow, 650, -110, 310, 250)
        $e.Graphics.FillEllipse($glow, 750, 40, 150, 130)
        $glow.Dispose()
    } catch { }
})
$form.Controls.Add($header)

$lblLogo = New-Object System.Windows.Forms.Label
$lblLogo.Text = '↓'
$lblLogo.Location = New-Object System.Drawing.Point(26, 23)
$lblLogo.Size = New-Object System.Drawing.Size(50, 50)
$lblLogo.TextAlign = 'MiddleCenter'
$lblLogo.Font = New-Object System.Drawing.Font('Arial', 25, [System.Drawing.FontStyle]::Bold)
$lblLogo.ForeColor = [System.Drawing.Color]::White
$lblLogo.BackColor = [System.Drawing.Color]::FromArgb(45, 255, 255, 255)
Set-RoundedRegion $lblLogo 14
$header.Controls.Add($lblLogo)

$title = New-Object System.Windows.Forms.Label
$title.Text = '视频下载面板'
$title.Location = New-Object System.Drawing.Point(94, 17)
$title.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 19, [System.Drawing.FontStyle]::Bold)
$title.ForeColor = [System.Drawing.Color]::White
$title.BackColor = [System.Drawing.Color]::Transparent
$title.AutoSize = $true
$header.Controls.Add($title)

$subtitle = New-Object System.Windows.Forms.Label
$subtitle.Text = '粘贴网址，剩下的交给它'
$subtitle.Location = New-Object System.Drawing.Point(97, 59)
$subtitle.Font = $fontSmall
$subtitle.ForeColor = [System.Drawing.Color]::FromArgb(222, 234, 255)
$subtitle.BackColor = [System.Drawing.Color]::Transparent
$subtitle.AutoSize = $true
$header.Controls.Add($subtitle)

$lblHeaderHint = New-Object System.Windows.Forms.Label
$lblHeaderHint.Text = '支持多个视频同时下载'
$lblHeaderHint.Location = New-Object System.Drawing.Point(632, 42)
$lblHeaderHint.Font = $fontSmall
$lblHeaderHint.ForeColor = [System.Drawing.Color]::FromArgb(230, 238, 255)
$lblHeaderHint.BackColor = [System.Drawing.Color]::Transparent
$lblHeaderHint.AutoSize = $true
$header.Controls.Add($lblHeaderHint)

# 网址卡片
$cardUrl = New-Card 24 118 812 138

$lblUrl = New-Object System.Windows.Forms.Label
$lblUrl.Text = '视频网址'
$lblUrl.Location = New-Object System.Drawing.Point(20, 15)
$lblUrl.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 10, [System.Drawing.FontStyle]::Bold)
$lblUrl.ForeColor = $cInk
$lblUrl.AutoSize = $true
$cardUrl.Controls.Add($lblUrl)

$lblUrlHint = New-Object System.Windows.Forms.Label
$lblUrlHint.Text = '一行一个，可连续粘贴多个'
$lblUrlHint.Location = New-Object System.Drawing.Point(96, 18)
$lblUrlHint.Font = $fontSmall
$lblUrlHint.ForeColor = $cSub
$lblUrlHint.AutoSize = $true
$cardUrl.Controls.Add($lblUrlHint)

$txtUrl = New-Object System.Windows.Forms.TextBox
$txtUrl.Location = New-Object System.Drawing.Point(20, 48)
$txtUrl.Size = New-Object System.Drawing.Size(772, 70)
$txtUrl.Multiline = $true
$txtUrl.ScrollBars = 'Vertical'
$txtUrl.WordWrap = $true
$txtUrl.BorderStyle = 'FixedSingle'
$txtUrl.Font = $fontUI
$txtUrl.BackColor = [System.Drawing.Color]::FromArgb(250, 252, 255)
$cardUrl.Controls.Add($txtUrl)

# 设置卡片
$cardOpt = New-Card 24 270 812 106

$lblMode = New-Object System.Windows.Forms.Label
$lblMode.Text = '下载清晰度'
$lblMode.Location = New-Object System.Drawing.Point(20, 15)
$lblMode.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9, [System.Drawing.FontStyle]::Bold)
$lblMode.ForeColor = $cSub
$lblMode.AutoSize = $true
$cardOpt.Controls.Add($lblMode)

$rbHD = New-Object System.Windows.Forms.RadioButton
$rbHD.Text = '最高画质（MKV）'
$rbHD.Location = New-Object System.Drawing.Point(20, 46)
$rbHD.AutoSize = $true
$rbHD.Checked = $true
$rbHD.Font = $fontUI
$rbHD.ForeColor = $cInk
$cardOpt.Controls.Add($rbHD)

$rbSD = New-Object System.Windows.Forms.RadioButton
$rbSD.Text = '兼容画质（MP4）'
$rbSD.Location = New-Object System.Drawing.Point(20, 74)
$rbSD.AutoSize = $true
$rbSD.Font = $fontSmall
$rbSD.ForeColor = $cSub
$cardOpt.Controls.Add($rbSD)

$sep1 = New-Object System.Windows.Forms.Panel
$sep1.Location = New-Object System.Drawing.Point(270, 18)
$sep1.Size = New-Object System.Drawing.Size(1, 70)
$sep1.BackColor = $cLine
$cardOpt.Controls.Add($sep1)

$lblConcurrent = New-Object System.Windows.Forms.Label
$lblConcurrent.Text = '同时下载'
$lblConcurrent.Location = New-Object System.Drawing.Point(296, 15)
$lblConcurrent.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9, [System.Drawing.FontStyle]::Bold)
$lblConcurrent.ForeColor = $cSub
$lblConcurrent.AutoSize = $true
$cardOpt.Controls.Add($lblConcurrent)

$cmbConcurrent = New-Object System.Windows.Forms.ComboBox
$cmbConcurrent.Location = New-Object System.Drawing.Point(296, 45)
$cmbConcurrent.Size = New-Object System.Drawing.Size(140, 30)
$cmbConcurrent.DropDownStyle = 'DropDownList'
$cmbConcurrent.Font = $fontUI
@('1 个', '2 个', '3 个', '4 个', '5 个', '6 个') | ForEach-Object { [void]$cmbConcurrent.Items.Add($_) }
$cmbConcurrent.SelectedIndex = 2
$cardOpt.Controls.Add($cmbConcurrent)

$sep2 = New-Object System.Windows.Forms.Panel
$sep2.Location = New-Object System.Drawing.Point(492, 18)
$sep2.Size = New-Object System.Drawing.Size(1, 70)
$sep2.BackColor = $cLine
$cardOpt.Controls.Add($sep2)

$lblProxyTitle = New-Object System.Windows.Forms.Label
$lblProxyTitle.Text = '加速通道'
$lblProxyTitle.Location = New-Object System.Drawing.Point(520, 15)
$lblProxyTitle.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9, [System.Drawing.FontStyle]::Bold)
$lblProxyTitle.ForeColor = $cSub
$lblProxyTitle.AutoSize = $true
$cardOpt.Controls.Add($lblProxyTitle)

$lblProxyStatus = New-Object System.Windows.Forms.Label
$lblProxyStatus.Text = '● 检测中…'
$lblProxyStatus.Location = New-Object System.Drawing.Point(520, 44)
$lblProxyStatus.Font = $fontUI
$lblProxyStatus.AutoSize = $true
$cardOpt.Controls.Add($lblProxyStatus)

$lblProxyHint = New-Object System.Windows.Forms.Label
$lblProxyHint.Text = '每次下载前都会自动检查'
$lblProxyHint.Location = New-Object System.Drawing.Point(520, 73)
$lblProxyHint.Font = $fontSmall
$lblProxyHint.ForeColor = $cSub
$lblProxyHint.AutoSize = $true
$cardOpt.Controls.Add($lblProxyHint)

# 主操作区
$btnDownload    = New-StyledButton '开始下载' 24 394 168 46 $cPrimary ([System.Drawing.Color]::White) ([System.Drawing.Color]::FromArgb(37, 82, 190)) $form
$btnPasteCookie = New-StyledButton '从剪贴板更新 Cookie' 204 394 300 46 ([System.Drawing.Color]::FromArgb(230, 246, 240)) ([System.Drawing.Color]::FromArgb(22, 130, 96)) ([System.Drawing.Color]::FromArgb(211, 238, 227)) $form
$btnOpen        = New-StyledButton '打开下载文件夹' 516 394 320 46 ([System.Drawing.Color]::White) $cInk ([System.Drawing.Color]::FromArgb(234, 239, 247)) $form
$btnCancel      = New-StyledButton '停止下载' 24 452 100 32 ([System.Drawing.Color]::FromArgb(253, 237, 237)) ([System.Drawing.Color]::FromArgb(190, 60, 60)) ([System.Drawing.Color]::FromArgb(249, 218, 218)) $form
$btnCancel.Enabled = $false
$btnClear       = New-StyledButton '清空日志' 136 452 100 32 ([System.Drawing.Color]::White) $cSub ([System.Drawing.Color]::FromArgb(234, 239, 247)) $form

# 进度条
$pb = New-Object System.Windows.Forms.ProgressBar
$pb.Location = New-Object System.Drawing.Point(250, 463)
$pb.Size = New-Object System.Drawing.Size(586, 12)
$pb.Minimum = 0
$pb.Maximum = 100
$pb.Value = 0
$form.Controls.Add($pb)

# 日志卡片
$cardLog = New-Card 24 498 812 170

$lblLog = New-Object System.Windows.Forms.Label
$lblLog.Text = '运行记录'
$lblLog.Location = New-Object System.Drawing.Point(20, 13)
$lblLog.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 10, [System.Drawing.FontStyle]::Bold)
$lblLog.ForeColor = $cInk
$lblLog.AutoSize = $true
$cardLog.Controls.Add($lblLog)

$lblLogHint = New-Object System.Windows.Forms.Label
$lblLogHint.Text = '下载进度和结果会显示在这里'
$lblLogHint.Location = New-Object System.Drawing.Point(96, 16)
$lblLogHint.Font = $fontSmall
$lblLogHint.ForeColor = $cSub
$lblLogHint.AutoSize = $true
$cardLog.Controls.Add($lblLogHint)

$txtLog = New-Object System.Windows.Forms.RichTextBox
$txtLog.Location = New-Object System.Drawing.Point(20, 43)
$txtLog.Size = New-Object System.Drawing.Size(772, 108)
$txtLog.Multiline = $true
$txtLog.ScrollBars = 'Vertical'
$txtLog.ReadOnly = $true
$txtLog.BackColor = [System.Drawing.Color]::FromArgb(250, 252, 255)
$txtLog.BorderStyle = 'FixedSingle'
$txtLog.Font = $fontLog
$cardLog.Controls.Add($txtLog)

# 状态栏
$lblStatus = New-Object System.Windows.Forms.Label
$lblStatus.Text = '就绪'
$lblStatus.Location = New-Object System.Drawing.Point(26, 682)
$lblStatus.Size = New-Object System.Drawing.Size(808, 24)
$lblStatus.Font = $fontSmall
$lblStatus.ForeColor = $cSub
$form.Controls.Add($lblStatus)

# ---------- 事件 ----------
$btnDownload.Add_Click({
    if ($script:busy) { Write-Log '请等当前任务结束' 'Red'; return }
    Refresh-ProxyStatus | Out-Null
    $urls = $txtUrl.Text -split "`r?`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ }
    if ($urls.Count -eq 0) { Write-Log '请先粘贴视频网址' 'Red'; return }
    $script:urlQueue.Clear()
    foreach ($u in $urls) { $script:urlQueue.Enqueue($u) }
    $script:totalUrls = $urls.Count
    $script:doneCount = 0
    $script:failCount = 0
    $script:cancelReq = $false
    $script:nextMode = if ($rbHD.Checked) { 'HD' } else { 'SD' }
    $script:busy = $true
    $btnDownload.Enabled = $false
    $btnCancel.Enabled = $true
    Set-Status ('开始下载，共 ' + $script:totalUrls + ' 个任务') 'DarkBlue'
    Pump-Queue
})

$btnCancel.Add_Click({
    $script:cancelReq = $true
    Write-Log '正在停止…' 'Red'
    $script:urlQueue.Clear()
    foreach ($item in $script:running) {
        try { if (-not $item.Proc.HasExited) { Kill-ProcessTree $item.Proc.Id } } catch { }
    }
})

$btnPasteCookie.Add_Click({ Update-CookiesFromClipboard })

$btnOpen.Add_Click({
    try {
        if (-not (Test-Path $DOWNLOADS)) { New-Item -ItemType Directory -Path $DOWNLOADS | Out-Null }
        Start-Process explorer.exe $DOWNLOADS
    } catch { Write-Log ('打开文件夹失败：' + $_.Exception.Message) 'Red' }
})

$btnClear.Add_Click({ $txtLog.Clear() })

# 定时器：刷新日志、进度、检测各任务结束、补位新任务
$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 200
$timer.Add_Tick({
    Drain-LogQueue

    if ($script:busy -and $script:totalUrls -gt 0) {
        $pct = [int](100 * $script:doneCount / $script:totalUrls)
        if ($pct -lt 0) { $pct = 0 }; if ($pct -gt 100) { $pct = 100 }
        try { $pb.Value = $pct } catch { }
    }

    if ($script:busy -and $script:running.Count -gt 0) {
        $finished = @()
        foreach ($item in $script:running) {
            try {
                if ($item.Proc.HasExited) {
                    $code = $item.Proc.ExitCode
                    Write-Trace ('进程退出, ExitCode={0} URL={1}' -f $code, $item.Url)
                    if ($code -eq 0) {
                        Write-Log ('下载完成：' + $item.Url) 'DarkGreen'
                    } else {
                        Write-Log ('下载失败（返回码 ' + $code + '）：' + $item.Url) 'Red'
                        $script:failCount++
                    }
                    $script:doneCount++
                    $finished += $item
                }
            } catch {
                $script:doneCount++
                $script:failCount++
                $finished += $item
            }
        }
        foreach ($f in $finished) { $script:running.Remove($f) }
        Pump-Queue
    }

    if ($script:busy -and $script:urlQueue.Count -eq 0 -and $script:running.Count -eq 0) {
        $script:busy = $false
        $btnDownload.Enabled = $true
        $btnCancel.Enabled = $false
        try { $pb.Value = 100 } catch { }
        if ($script:cancelReq) {
            Write-Log '已停止' 'Red'
        } else {
            $ok = $script:totalUrls - $script:failCount
            Write-Log ('全部任务结束：成功 ' + $ok + ' 个，失败 ' + $script:failCount + ' 个') 'DarkGreen'
        }
        Set-Status '就绪' 'Black'
    } elseif ($script:busy) {
        Set-Status ('下载中 ' + $script:doneCount + '/' + $script:totalUrls + '（进行中 ' + $script:running.Count + '，等待 ' + $script:urlQueue.Count + '）') 'DarkBlue'
    }
})
$timer.Start()

$form.Add_FormClosing({
    foreach ($item in $script:running) {
        try { if (-not $item.Proc.HasExited) { Kill-ProcessTree $item.Proc.Id } } catch { }
    }
    $timer.Stop()
})

Write-Log '面板已就绪。贴上网址（一行一个），选好清晰度和同时下载数，点“开始下载”。' 'DarkGreen'
Write-Log ('下载工具：' + $(if (Test-Path $YTDLP) { '正常' } else { '缺失' }) + '    登录信息：' + $(if (Test-Path $COOKIES) { '正常' } else { '缺失，请点“从剪贴板更新 Cookie”' })) 'Gray'
Refresh-ProxyStatus | Out-Null
Check-Update
Write-Trace 'WinForms loaded'

[void]$form.ShowDialog()
