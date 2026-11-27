# BBDown 简易版 - 解析 / MP3·MP4 下载 / 下载列表
#Requires -Version 5.1
$ErrorActionPreference = 'Stop'
$firstInstance = $false
$script:InstanceLock = [Threading.Mutex]::new($false, 'Local\BBDownGui.SingleInstance', [ref]$firstInstance)
if (-not $firstInstance) {
  $script:InstanceLock.Dispose()
  return
}
try {
Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Windows.Forms, System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

$script:AppDir = 'D:\BBDown'
$script:BBDown = Join-Path $script:AppDir 'BBDown.exe'
$script:Ffmpeg = 'D:\DownKyi\ffmpeg.exe'
if (-not (Test-Path $script:Ffmpeg)) {
  $alt = Join-Path $script:AppDir 'ffmpeg.exe'
  if (Test-Path $alt) { $script:Ffmpeg = $alt } else { $script:Ffmpeg = '' }
}
$script:ConfigPath = Join-Path $script:AppDir 'gui\settings.json'
$script:DefaultDir = Join-Path $script:AppDir 'downloads'
$script:LastClip = ''
$script:LastToastUrl = ''
$script:LastToastAt = [datetime]::MinValue
$script:ReallyQuit = $false
$script:ToastWindow = $null
$script:PendingUrl = $null
$script:CurrentUrl = $null
$script:Jobs = New-Object System.Collections.ArrayList
$script:JobSeq = 0
$script:MaxParallel = 2
$script:PollTimer = $null
$script:TitleCache = @{}
$script:ToastCloseTimer = $null
$script:FlowTestFlag = Join-Path $script:AppDir 'gui\flow_test.flag'
$script:FlowTestStatus = Join-Path $script:AppDir 'gui\flow_test_status.json'
$script:FlowTestAdded = Join-Path $script:AppDir 'gui\flow_test_added.txt'

New-Item -ItemType Directory -Force -Path (Join-Path $script:AppDir 'gui'), $script:DefaultDir | Out-Null

function Write-FlowTestStatus {
  if (-not (Test-Path -LiteralPath $script:FlowTestFlag)) { return }
  try {
    $running = @($script:Jobs | Where-Object { $_.Status -in '下载中','转MP3中','排队中' }).Count
    $done = @($script:Jobs | Where-Object { $_.Status -eq '完成' }).Count
    $fail = @($script:Jobs | Where-Object { $_.Status -eq '失败' }).Count
    $obj = [pscustomobject]@{
      Total   = $script:Jobs.Count
      Running = $running
      Done    = $done
      Fail    = $fail
      Alive   = $true
      Updated = (Get-Date -Format 'o')
    }
    ($obj | ConvertTo-Json -Compress) | Set-Content -LiteralPath $script:FlowTestStatus -Encoding UTF8 -Force
  } catch {}
}

function Save-Settings {
  [pscustomobject]@{
    DownloadDir    = [string]$script:TxtDir.Text
    ClipboardWatch = [bool]$script:ChkClip.IsChecked
  } | ConvertTo-Json | Set-Content -Path $script:ConfigPath -Encoding UTF8
}

function Get-Settings {
  $dir = $script:DefaultDir; $watch = $true
  if (Test-Path $script:ConfigPath) {
    try {
      $j = Get-Content $script:ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
      if ($j.DownloadDir) { $dir = [string]$j.DownloadDir }
      if ($null -ne $j.ClipboardWatch) { $watch = [bool]$j.ClipboardWatch }
    } catch {}
  }
  try {
    $dir = Resolve-DownloadDirectory $dir
  } catch {
    $dir = $script:DefaultDir
  }
  @{ Dir = $dir; Watch = $watch }
}

function Resolve-DownloadDirectory([string]$Path) {
  if ([string]::IsNullOrWhiteSpace($Path)) { throw '请先选择下载目录' }
  $fullPath = [IO.Path]::GetFullPath($Path.Trim())
  [void][IO.Directory]::CreateDirectory($fullPath)
  return $fullPath
}

function Get-CleanBilibiliUrl([string]$raw) {
  if ([string]::IsNullOrWhiteSpace($raw)) { return $null }
  $text = $raw.Trim()
  if ($text -match '(BV[0-9A-Za-z]+)') { return "https://www.bilibili.com/video/$($Matches[1])" }
  if ($text -match '(?i)\b(av\d+)\b') { return "https://www.bilibili.com/video/$($Matches[1])" }
  if ($text -match '(https?://(?:www\.)?bilibili\.com/video/[^\s?&#]+)') { return $Matches[1].TrimEnd('/') }
  if ($text -match '(https?://b23\.tv/[^\s]+)') { return ($Matches[1] -split '[?\s]')[0] }
  $null
}

function Get-Bvid([string]$url) {
  if ($url -match '(BV[0-9A-Za-z]+)') { return $Matches[1] }
  if ($url -match '(?i)(av\d+)') { return $Matches[1] }
  $url
}

function Test-WeakTitle([string]$title, [string]$url) {
  if ([string]::IsNullOrWhiteSpace($title)) { return $true }
  if ($title -match '^BV[0-9A-Za-z]+$') { return $true }
  if ($title -match '(?i)^av\d+$') { return $true }
  if ($url -and $title -eq $url) { return $true }
  $bv = Get-Bvid $url
  if ($bv -and $title -eq $bv) { return $true }
  return $false
}

function Set-CachedTitle([string]$url, [string]$title) {
  if (-not $url -or -not $title -or (Test-WeakTitle $title $url)) { return }
  if (-not $script:TitleCache) { $script:TitleCache = @{} }
  $script:TitleCache[$url] = $title
  $bv = Get-Bvid $url
  if ($bv) { $script:TitleCache[$bv] = $title }
}

function Get-CachedTitle([string]$url) {
  if (-not $script:TitleCache) { return $null }
  if ($url -and $script:TitleCache.ContainsKey($url)) { return [string]$script:TitleCache[$url] }
  $bv = Get-Bvid $url
  if ($bv -and $script:TitleCache.ContainsKey($bv)) { return [string]$script:TitleCache[$bv] }
  $null
}

function Sync-JobTitlesFromCache {
  $changed = $false
  foreach ($j in @($script:Jobs)) {
    if (-not (Test-WeakTitle ([string]$j.Title) $j.Url)) { continue }
    $cached = Get-CachedTitle $j.Url
    if ($cached -and -not (Test-WeakTitle $cached $j.Url) -and $cached -ne $j.Title) {
      $j.Title = $cached
      $changed = $true
    }
  }
  if ($changed) { Refresh-JobList }
}

function Set-Status([string]$text) { $script:TxtStatus.Text = $text }

function Show-MainWindow {
  $script:Window.Show()
  $script:Window.WindowState = 'Normal'
  [void]$script:Window.Activate()
}

function Hide-Toast {
  if ($script:ToastCloseTimer) { try { $script:ToastCloseTimer.Stop() } catch {}; $script:ToastCloseTimer = $null }
  if ($script:ToastWindow) { try { $script:ToastWindow.Close() } catch {}; $script:ToastWindow = $null }
}

function Switch-ToListTab {
  if ($script:Tabs) { $script:Tabs.SelectedIndex = 1 }
}

function New-JobObject([string]$Title, [string]$Mode, [string]$Url, [string]$Dir) {
  $script:JobSeq++
  $prog = Join-Path $env:TEMP ("bbdown_job_{0}.prog" -f $script:JobSeq)
  $cleanProgress = @(
    'PROGRESS=0'
    'TITLE='
    'STAGE=queue'
    'FILE='
  ) -join [Environment]::NewLine
  [IO.File]::WriteAllText($prog, $cleanProgress, [Text.UTF8Encoding]::new($false))
  [pscustomobject]@{
    Id               = $script:JobSeq
    Title            = $Title
    Mode             = $Mode
    Url              = $Url
    Dir              = $Dir
    Status           = '排队中'
    Progress         = 0
    ProgressFile     = $prog
    File             = ''
    Error            = ''
    Created          = Get-Date
    LastProgressAt   = Get-Date
    LastProgressSeen = 0
    Ps               = $null
    Rs               = $null
    Handle           = $null
    Process          = $null
    WorkerScript     = ''
    ResultFile       = ''
    Started          = $false
    WorkDir          = ''
    Finishing        = $false
  }
}

function Write-RuntimeLog([string]$msg) {
  try {
    $line = ('[{0}] {1}' -f (Get-Date -Format 'HH:mm:ss'), $msg)
    Add-Content -LiteralPath (Join-Path $script:AppDir 'gui\runtime.log') -Value $line -Encoding UTF8 -EA SilentlyContinue
  } catch {}
}

function Test-JobProcessAlive($j) {
  if (-not $j.Process) { return $false }
  try { $j.Process.Refresh() } catch { return $false }
  try { return -not $j.Process.HasExited } catch { return $false }
}

function Remove-EmptyJobDirectory([string]$Path) {
  if (-not $Path -or (Split-Path -Leaf $Path) -notmatch '^_job_\d+_[0-9a-f]{8}$') { return }
  try {
    if ([IO.File]::GetAttributes($Path) -band [IO.FileAttributes]::ReparsePoint) { return }
    [IO.Directory]::Delete($Path, $false)
  } catch [System.IO.IOException] {
  } catch [System.UnauthorizedAccessException] {}
}

function Dispose-JobRunspace($j, [bool]$ForceStop = $false) {
  $proc = $j.Process
  $workerExited = $false
  try { $workerExited = $proc -and $proc.HasExited } catch {}
  $ps = $j.Ps
  $rs = $j.Rs
  $j.Process = $null
  $j.Ps = $null
  $j.Rs = $null
  $j.Handle = $null
  if ($ForceStop -and $proc -and -not $proc.HasExited) {
    try { $proc.Kill() } catch {}
  }
  try { if ($proc) { $proc.Dispose() } } catch {}
  # worker 的当前目录是 WorkDir，退出后再清理空目录。
  if ($workerExited) { Remove-EmptyJobDirectory $j.WorkDir }
  # 兼容旧 runspace 字段
  if ($ForceStop -and $ps) {
    [void][System.Threading.ThreadPool]::QueueUserWorkItem({
      param($state)
      $p = $state[0]; $r = $state[1]
      try { if ($p) { $p.Stop() } } catch {}
      try { if ($p) { $p.Dispose() } } catch {}
      try { if ($r) { $r.Close(); $r.Dispose() } } catch {}
    }, [object[]]@($ps, $rs))
    return
  }
  try { if ($ps) { $ps.Dispose() } } catch {}
  try { if ($rs) { $rs.Close(); $rs.Dispose() } } catch {}
  if ($j.WorkerScript -and (Test-Path -LiteralPath $j.WorkerScript)) {
    Remove-Item -LiteralPath $j.WorkerScript -Force -EA SilentlyContinue
  }
}

function Refresh-JobList {
  if (-not $script:LstJobs) { return }
  $selectedId = $null
  try {
    if ($script:LstJobs.SelectedItem -and $script:LstJobs.SelectedItem.Tag) {
      $selectedId = $script:LstJobs.SelectedItem.Tag.Id
    }
  } catch {}
  $script:LstJobs.Items.Clear()
  foreach ($j in @($script:Jobs | Sort-Object Id -Descending)) {
    $icon = switch ($j.Status) {
      '完成' { '✓' }
      '失败' { '✗' }
      '下载中' { '↓' }
      '转MP3中' { '♪' }
      default { '…' }
    }
    $pct = [int]$j.Progress
    if ($j.Status -eq '完成') { $pct = 100 }
    $name = if ($j.Title) { $j.Title } else { $j.Url }
    if ($name.Length -gt 48) { $name = $name.Substring(0, 48) + '…' }
    $line = "{0}  [{1} {2}%]  {3}  ·  {4}" -f $icon, $j.Status, $pct, $(if ($j.Mode -eq 'audio') { 'MP3' } else { 'MP4' }), $name
    if ($j.Status -eq '失败' -and $j.Error) {
      $line += "  ($($j.Error.Substring(0, [Math]::Min(36, $j.Error.Length))))"
    }
    $item = New-Object System.Windows.Controls.ListBoxItem
    $item.Content = $line
    $item.Tag = $j
    $item.Padding = '8,6'
    [void]$script:LstJobs.Items.Add($item)
    if ($selectedId -and $j.Id -eq $selectedId) { $script:LstJobs.SelectedItem = $item }
  }
  $running = @($script:Jobs | Where-Object { $_.Status -in '下载中','转MP3中' }).Count
  $queued = @($script:Jobs | Where-Object { $_.Status -eq '排队中' }).Count
  $done = @($script:Jobs | Where-Object { $_.Status -eq '完成' }).Count
  $script:TxtListSummary.Text = "下载中 $running  ·  排队 $queued  ·  已完成 $done  ·  共 $($script:Jobs.Count)（同时最多 $($script:MaxParallel) 个）"
}

function Read-ProgressText([string]$path) {
  if (-not $path -or -not (Test-Path -LiteralPath $path)) { return $null }
  for ($i = 0; $i -lt 5; $i++) {
    try {
      return [IO.File]::ReadAllText($path, [Text.UTF8Encoding]::new($false))
    } catch {
      Start-Sleep -Milliseconds (30 * ($i + 1))
    }
  }
  return $null
}

function Update-RunningJobProgress {
  $changed = $false
  foreach ($j in @($script:Jobs)) {
    if ($j.Started -ne $true) { continue }
    if ($j.Status -notin '下载中','转MP3中') { continue }
    if (-not $j.ProgressFile) { continue }
    try {
      $txt = Read-ProgressText $j.ProgressFile
      if (-not $txt) { continue }
      if ($txt -match '(?m)^PROGRESS=(\d+)') {
        $p = [Math]::Min(99, [int]$Matches[1])
        if ($p -eq 100) { $p = 99 }
        if ($p -ne $j.Progress) {
          $j.Progress = $p
          $j.LastProgressAt = Get-Date
          $j.LastProgressSeen = $p
          $changed = $true
        }
      }
      if ($txt -match '(?m)^TITLE=(.+)$') {
        $t = $Matches[1].Trim()
        if ($t -and $t -ne $j.Title) {
          $incomingWeak = Test-WeakTitle $t $j.Url
          $currentWeak = Test-WeakTitle ([string]$j.Title) $j.Url
          if ((-not $incomingWeak) -or $currentWeak) {
            $j.Title = $t
            $changed = $true
          }
        }
      }
      if ($txt -match '(?m)^FILE=(.+)$') {
        $f = $Matches[1].Trim()
        if ($f -and $f -ne $j.File) { $j.File = $f; $changed = $true }
      }
      if ($txt -match '(?m)^STAGE=(.+)$') {
        $s = $Matches[1].Trim()
        $ns = switch ($s) {
          'convert' { '转MP3中' }
          'download' { '下载中' }
          default { $j.Status }
        }
        if ($ns -ne $j.Status -and $j.Status -notin '完成','失败') { $j.Status = $ns; $changed = $true }
      }
    } catch {}
  }
  if ($changed) { Refresh-JobList }
}

function Try-RecoverJobFromDisk($j) {
  # 进度文件里已有最终路径
  if ($j.File -and (Test-Path -LiteralPath $j.File) -and ((Get-Item -LiteralPath $j.File).Length -gt 1000)) {
    return [string]$j.File
  }
  $txt = Read-ProgressText $j.ProgressFile
  if ($txt -match '(?m)^FILE=(.+)$') {
    $f = $Matches[1].Trim()
    if ($f -and (Test-Path -LiteralPath $f) -and ((Get-Item -LiteralPath $f).Length -gt 1000)) {
      return $f
    }
  }
  # 标题近似匹配（BBDown 会把 /| 等替换成 _）
  if ($j.Mode -eq 'audio' -and $j.Title -and -not (Test-WeakTitle ([string]$j.Title) $j.Url)) {
    $norm = { param($s) (($s -replace '[\\/:*?"<>|｜]', '_') -replace '\s+', ' ').Trim() }
    $want = & $norm ([string]$j.Title)
    $hit = Get-ChildItem -LiteralPath $j.Dir -File -EA SilentlyContinue | Where-Object {
      $_.Extension -ieq '.mp3' -and $_.Length -gt 1000 -and ((& $norm $_.BaseName) -eq $want -or $_.BaseName -like ($want.Substring(0, [Math]::Min(20, $want.Length)) + '*'))
    } | Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if ($hit) { return $hit.FullName }
    # 界面线程不做 ffmpeg 转码，只认已有 mp3
  }
  if ($j.WorkDir -and (Test-Path -LiteralPath $j.WorkDir)) {
    $own = Get-ChildItem -LiteralPath $j.WorkDir -File -EA SilentlyContinue |
      Where-Object { $_.Extension -ieq '.mp3' -and $_.Length -gt 1000 } |
      Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if ($own) {
      $dest = Join-Path $j.Dir $own.Name
      if ($own.FullName -ne $dest) {
        try {
          if (Test-Path -LiteralPath $dest) { Remove-Item -LiteralPath $dest -Force -EA SilentlyContinue }
          Copy-Item -LiteralPath $own.FullName -Destination $dest -Force -EA SilentlyContinue
          if ((Test-Path -LiteralPath $dest) -and ((Get-Item -LiteralPath $dest).Length -gt 1000)) { return $dest }
        } catch {}
        return $own.FullName
      }
      return $own.FullName
    }
  }
  return $null
}

function Mark-JobCompleted($j, [string]$file, [string]$reason = '') {
  $j.Finishing = $true
  $j.Status = '完成'
  $j.Progress = 100
  $j.File = $file
  $j.Error = ''
  if (-not $j.Title -or (Test-WeakTitle ([string]$j.Title) $j.Url)) {
    $j.Title = [IO.Path]::GetFileNameWithoutExtension($file)
  }
  Dispose-JobRunspace $j $true
  $msg = "完成：$($j.Title)"
  if ($reason) { $msg = "完成（$reason）：$($j.Title)" }
  Set-Status $msg
}

function Watch-StuckJobs {
  $changed = $false
  foreach ($j in @($script:Jobs)) {
    if ($j.Status -notin '下载中','转MP3中') { continue }
    if (-not $j.Started) { continue }
    # Finishing 超过 20 秒仍未变成完成/失败：复位，避免永久卡死
    if ($j.Finishing -and $j.Status -in '下载中','转MP3中') {
      $idleFinish = 20
      if ($j.LastProgressAt -and ((Get-Date) - [datetime]$j.LastProgressAt).TotalSeconds -gt $idleFinish) {
        Write-RuntimeLog ("reset Finishing job=" + $j.Id)
        $j.Finishing = $false
      } else {
        continue
      }
    }
    if ($j.Finishing) { continue }
    if (-not $j.LastProgressAt) { $j.LastProgressAt = Get-Date; $j.LastProgressSeen = [int]$j.Progress }
    $idleSec = ((Get-Date) - [datetime]$j.LastProgressAt).TotalSeconds

    $txt = Read-ProgressText $j.ProgressFile
    $fileReady = $false
    $fp = $null
    if ($txt -match '(?m)^FILE=(.+)$') {
      $fp = $Matches[1].Trim()
      if ($fp -and (Test-Path -LiteralPath $fp) -and ((Get-Item -LiteralPath $fp).Length -gt 1000)) {
        $j.File = $fp
        $fileReady = $true
      }
    }
    if (-not $fileReady) {
      try {
        $fp2 = Try-RecoverJobFromDisk $j
        if ($fp2) { $fp = $fp2; $j.File = $fp2; $fileReady = $true }
      } catch {}
    }

    $stillRunning = (Test-JobProcessAlive $j) -or ($j.Handle -and -not $j.Handle.IsCompleted)

    # worker 退出后再标完成；否则可能在它搬运成品前把进程终止
    if (-not $stillRunning -and $fileReady -and $fp) {
      Mark-JobCompleted $j $fp '收尾'
      $changed = $true
      continue
    }

    # 工作进程已退出但状态还在下载中：立刻按结果收尾，否则会永久占坑
    if (-not $stillRunning -and $j.Process) {
      $j.Finishing = $true
      $recovered = $null
      try { $recovered = Try-RecoverJobFromDisk $j } catch {}
      if (-not $recovered -and $j.ResultFile -and (Test-Path -LiteralPath $j.ResultFile)) {
        try {
          $rj = Get-Content -LiteralPath $j.ResultFile -Raw -Encoding UTF8 | ConvertFrom-Json
          if ($rj.Ok -and $rj.File -and (Test-Path -LiteralPath ([string]$rj.File))) { $recovered = [string]$rj.File }
          elseif (-not $rj.Ok -and $rj.Error) { $j.Error = [string]$rj.Error }
        } catch {}
      }
      if ($recovered) {
        Mark-JobCompleted $j $recovered
      } else {
        Dispose-JobRunspace $j $false
        $j.Status = '失败'
        if (-not $j.Error) { $j.Error = '下载进程已结束但没有输出文件' }
        Set-Status "失败：$($j.Title) — $($j.Error)"
      }
      $changed = $true
      continue
    }

    # 下载进度是估算值，75% 后由 worker 管理下载超时及重试。
    $idleLimit = if ($j.Process -and $j.Status -eq '下载中') { 1920 } else { 180 }
    if ($stillRunning -and $idleSec -ge $idleLimit) {
      $j.Finishing = $true
      $recovered = $null
      try { $recovered = Try-RecoverJobFromDisk $j } catch {}
      Dispose-JobRunspace $j $true
      if ($recovered) {
        Mark-JobCompleted $j $recovered '超时恢复'
      } else {
        $j.Status = '失败'
        $j.Error = '下载卡住超时，请重新下载'
        $j.Finishing = $true
        Set-Status "失败：$($j.Title) — 卡住超时"
      }
      $changed = $true
    }
  }
  if ($changed) { Refresh-JobList }
}

function New-DownloadScript([string]$Url, [string]$OutDir, [string]$WorkDir, [string]$Mode, [string]$Bb, [string]$Ff, [string]$ProgressFile, [string]$Title, [string]$ResultFile) {
  $u = $Url.Replace("'", "''"); $od = $OutDir.Replace("'", "''"); $wd = $WorkDir.Replace("'", "''")
  $b = $Bb.Replace("'", "''"); $f = $Ff.Replace("'", "''"); $m = $Mode.Replace("'", "''")
  $pf = $ProgressFile.Replace("'", "''"); $ti = ($Title -replace "'", "''"); $rf = $ResultFile.Replace("'", "''")
  @"
`$ErrorActionPreference = 'Stop'
`$Url='$u'; `$OutDir='$od'; `$WorkDir='$wd'; `$Mode='$m'; `$Bb='$b'; `$Ff='$f'; `$ProgressFile='$pf'; `$ResultFile='$rf'
`$Dir = `$WorkDir
function Write-ResultFile([bool]`$Ok, [string]`$FilePath, [string]`$TitleText, [string]`$ErrText) {
  `$o = [pscustomobject]@{ Ok = `$Ok; File = `$FilePath; Title = `$TitleText; Error = `$ErrText }
  (`$o | ConvertTo-Json -Compress) | Set-Content -LiteralPath `$ResultFile -Encoding UTF8 -Force
}
try {
if (-not (Test-Path `$OutDir)) { New-Item -ItemType Directory -Force -Path `$OutDir | Out-Null }
if (-not (Test-Path `$WorkDir)) { New-Item -ItemType Directory -Force -Path `$WorkDir | Out-Null }
`$before = @(Get-ChildItem -LiteralPath `$Dir -File -EA SilentlyContinue | ForEach-Object FullName)
`$script:ProgTitle = '$ti'
`$script:ProgValue = 1
`$script:ProgStage = 'download'

`$script:ProgFile = ''

function Write-ProgressFile {
  param([int]`$Progress = -1, [string]`$Title = `$null, [string]`$Stage = `$null, [string]`$File = `$null)
  if (`$Progress -ge 0) { `$script:ProgValue = `$Progress }
  if (`$PSBoundParameters.ContainsKey('Title') -and `$null -ne `$Title -and `$Title -ne '') { `$script:ProgTitle = `$Title }
  if (`$Stage) { `$script:ProgStage = `$Stage }
  if (`$PSBoundParameters.ContainsKey('File') -and `$null -ne `$File) { `$script:ProgFile = `$File }
  `$t = `$script:ProgTitle
  if (-not `$t) { `$t = '' }
  `$f = `$script:ProgFile
  if (-not `$f) { `$f = '' }
  `$content = @(
    ('PROGRESS=' + [int]`$script:ProgValue)
    ('TITLE=' + `$t)
    ('STAGE=' + `$script:ProgStage)
    ('FILE=' + `$f)
  ) -join [Environment]::NewLine
  # 进度文件可能被 UI 同时读取，写失败时重试，避免 98% 误报失败
  for (`$i = 0; `$i -lt 8; `$i++) {
    try {
      [IO.File]::WriteAllText(`$ProgressFile, `$content, [Text.UTF8Encoding]::new(`$false))
      break
    } catch {
      Start-Sleep -Milliseconds (40 * (`$i + 1))
    }
  }
}

function Invoke-Tool(`$file, `$argLine, `$work, `$trackProgress) {
  `$outFile = Join-Path `$env:TEMP ('bbd_out_' + [guid]::NewGuid().ToString('N') + '.txt')
  `$errFile = Join-Path `$env:TEMP ('bbd_err_' + [guid]::NewGuid().ToString('N') + '.txt')
  try {
    `$p = Start-Process -FilePath `$file -ArgumentList `$argLine -WorkingDirectory `$work -RedirectStandardOutput `$outFile -RedirectStandardError `$errFile -WindowStyle Hidden -PassThru
    `$deadline = (Get-Date).AddMinutes(15)
    while (-not `$p.HasExited) {
      if ((Get-Date) -gt `$deadline) {
        try { `$p.Kill() } catch {}
        throw '下载超时（超过15分钟无结束）'
      }
      Start-Sleep -Milliseconds 600
      if (`$trackProgress -and `$script:ProgValue -lt 75) {
        `$script:ProgValue = [Math]::Min(75, `$script:ProgValue + 3)
        Write-ProgressFile
      }
    }
    Start-Sleep -Milliseconds 150
    `$out = ''
    if (Test-Path -LiteralPath `$outFile) {
      `$out = [IO.File]::ReadAllText(`$outFile, [Text.Encoding]::Default)
    }
    if (Test-Path -LiteralPath `$errFile) {
      `$out = `$out + [Environment]::NewLine + [IO.File]::ReadAllText(`$errFile, [Text.Encoding]::Default)
    }
    [pscustomobject]@{ Code=`$p.ExitCode; Out=`$out }
  } finally {
    Remove-Item -LiteralPath `$outFile,`$errFile -Force -ErrorAction SilentlyContinue
  }
}

function Convert-WithFfmpeg(`$ff, `$srcPath, `$destMp3) {
  `$tmpIn = Join-Path `$env:TEMP ('bbdown_' + [guid]::NewGuid().ToString('N') + '.m4a')
  `$tmpOut = Join-Path `$env:TEMP ('bbdown_' + [guid]::NewGuid().ToString('N') + '.mp3')
  try {
    # 若目标已存在且有效，直接视为成功（避免重复转码/误报）
    if ((Test-Path -LiteralPath `$destMp3) -and ((Get-Item -LiteralPath `$destMp3).Length -gt 1000)) {
      Remove-Item -LiteralPath `$srcPath -Force -ErrorAction SilentlyContinue
      return `$destMp3
    }
    Copy-Item -LiteralPath `$srcPath -Destination `$tmpIn -Force
    `$p = Start-Process -FilePath `$ff -ArgumentList @(
      '-y','-nostats','-loglevel','error',
      '-i', `$tmpIn,
      '-vn','-codec:a','libmp3lame','-qscale:a','2',
      `$tmpOut
    ) -Wait -PassThru -WindowStyle Hidden
    if (-not (Test-Path -LiteralPath `$tmpOut) -or ((Get-Item -LiteralPath `$tmpOut).Length -lt 1000)) {
      throw ('MP3转换失败(code=' + `$p.ExitCode + ')')
    }
    if (Test-Path -LiteralPath `$destMp3) { Remove-Item -LiteralPath `$destMp3 -Force -ErrorAction SilentlyContinue }
    [IO.File]::Copy(`$tmpOut, `$destMp3, `$true)
    Remove-Item -LiteralPath `$tmpOut -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath `$srcPath -Force -ErrorAction SilentlyContinue
    return `$destMp3
  } finally {
    Remove-Item -LiteralPath `$tmpIn,`$tmpOut -Force -ErrorAction SilentlyContinue
  }
}

function Format-BbError(`$out, `$code) {
  `$lines = @(`$out -split "`r?`n" | Where-Object {
    `$_ -and `$_ -notmatch 'BBDown version|遇到问题请首先|https://github.com|请尝试升级'
  })
  `$msg = (`$lines | Select-Object -Last 6) -join ' | '
  if (-not `$msg) { `$msg = "退出码 `$code" }
  return `$msg
}

Write-ProgressFile -Progress 5 -Stage 'download'
`$argList = New-Object Collections.Generic.List[string]
if (`$Mode -eq 'audio') { [void]`$argList.Add('--audio-only') }
[void]`$argList.Add(`$Url)
[void]`$argList.Add('--work-dir'); [void]`$argList.Add(`$WorkDir)
if (`$Ff -and (Test-Path `$Ff)) { [void]`$argList.Add('--ffmpeg-path'); [void]`$argList.Add(`$Ff) }
`$argLine = (`$argList | ForEach-Object { if (`$_ -match '[\s"]') { '"' + (`$_ -replace '"','\"') + '"' } else { `$_ } }) -join ' '
`$r = Invoke-Tool `$Bb `$argLine `$WorkDir `$true
if (`$r.Out -match 'net_http_ssl_connection_failed|HttpRequestException|connection reset') {
  Start-Sleep -Seconds 2
  `$r = Invoke-Tool `$Bb `$argLine `$WorkDir `$true
} elseif (`$r.Code -ne 0 -and `$r.Out -match '尝试将.+强制替换为') {
  `$r = Invoke-Tool `$Bb (`$argLine + ' --force-replace-host false') `$WorkDir `$true
}
if (`$r.Out -match '视频标题:\s*(.+)') {
  Write-ProgressFile -Title (`$Matches[1].Trim()) -Progress 82 -Stage 'download'
} else {
  Write-ProgressFile -Progress 82 -Stage 'download'
}

`$after = @(Get-ChildItem -LiteralPath `$WorkDir -File -EA SilentlyContinue)
`$newFiles = @(`$after | Where-Object { `$before -notcontains `$_.FullName })
`$final = `$null

if (`$Mode -eq 'audio') {
  `$audio = `$newFiles | Where-Object { `$_.Extension -match '\.(m4a|aac|mp3|flac|wav)$' -and `$_.Length -gt 1000 } | Sort-Object LastWriteTime -Descending | Select-Object -First 1
  if (-not `$audio) { `$audio = `$after | Where-Object { `$_.Extension -match '\.(m4a|aac|mp3)$' -and `$_.Length -gt 1000 } | Sort-Object LastWriteTime -Descending | Select-Object -First 1 }
  if (-not `$audio) {
    throw ('下载失败: ' + (Format-BbError `$r.Out `$r.Code))
  }
  `$nameFromFile = [IO.Path]::GetFileNameWithoutExtension(`$audio.Name)
  if (-not `$script:ProgTitle -or `$script:ProgTitle -match '^BV') { Write-ProgressFile -Title `$nameFromFile -Progress 84 -Stage 'convert' }
  else { Write-ProgressFile -Progress 84 -Stage 'convert' }
  if (`$audio.Extension -ieq '.mp3' -and `$audio.Length -gt 1000) {
    `$final = `$audio.FullName
    Write-ProgressFile -Progress 98 -Stage 'convert' -File `$final
  } else {
    if (-not `$Ff -or -not (Test-Path `$Ff)) { throw '需要 ffmpeg 才能转 MP3' }
    Write-ProgressFile -Progress 90 -Stage 'convert'
    `$destMp3 = [IO.Path]::Combine(`$audio.DirectoryName, (`$audio.BaseName + '.mp3'))
    `$final = Convert-WithFfmpeg `$Ff `$audio.FullName `$destMp3
    Write-ProgressFile -Progress 98 -Stage 'convert' -File `$final
  }
} else {
  `$video = `$newFiles | Where-Object { `$_.Extension -match '\.(mp4|mkv|flv)$' -and `$_.Length -gt 1000 } | Sort-Object LastWriteTime -Descending | Select-Object -First 1
  if (-not `$video) { `$video = `$after | Where-Object { `$_.Extension -match '\.(mp4|mkv)$' -and `$_.Length -gt 1000 } | Sort-Object LastWriteTime -Descending | Select-Object -First 1 }
  if (-not `$video) {
    throw ('下载失败: ' + (Format-BbError `$r.Out `$r.Code))
  }
  if (-not `$script:ProgTitle -or `$script:ProgTitle -match '^BV') { `$script:ProgTitle = [IO.Path]::GetFileNameWithoutExtension(`$video.Name); Write-ProgressFile }
  `$final = `$video.FullName
  Write-ProgressFile -Progress 98 -File `$final
}

# 把成品移到用户下载目录，并清理私有临时目录
`$leaf = [IO.Path]::GetFileName(`$final)
`$destFinal = Join-Path `$OutDir `$leaf
if (`$final -ne `$destFinal) {
  if (Test-Path -LiteralPath `$destFinal) { Remove-Item -LiteralPath `$destFinal -Force -ErrorAction SilentlyContinue }
  [IO.File]::Copy(`$final, `$destFinal, `$true)
  `$final = `$destFinal
}
Get-ChildItem -LiteralPath `$WorkDir -Force -EA SilentlyContinue | ForEach-Object {
  Remove-Item -LiteralPath `$_.FullName -Recurse -Force -ErrorAction SilentlyContinue
}
try { Remove-Item -LiteralPath `$WorkDir -Force -ErrorAction SilentlyContinue } catch {}

Write-ProgressFile -Progress 100 -File `$final
Write-ResultFile `$true `$final `$script:ProgTitle ''
} catch {
  `$msg = `$_.Exception.Message
  if (-not `$msg) { `$msg = [string]`$_ }
  try { Write-ProgressFile -Progress ([Math]::Max(1, [int]`$script:ProgValue)) } catch {}
  Write-ResultFile `$false '' `$script:ProgTitle `$msg
  exit 1
}
"@
}

function Start-JobRunspace($job) {
  $job.WorkDir = Join-Path $job.Dir ('_job_{0}_{1}' -f $job.Id, [guid]::NewGuid().ToString('N').Substring(0, 8))
  New-Item -ItemType Directory -Force -Path $job.WorkDir | Out-Null
  $job.ResultFile = Join-Path $env:TEMP ("bbdown_job_{0}.result" -f $job.Id)
  $job.WorkerScript = Join-Path $env:TEMP ("bbdown_worker_{0}.ps1" -f $job.Id)
  Remove-Item -LiteralPath $job.ResultFile -Force -EA SilentlyContinue
  @(
    'PROGRESS=1'
    ('TITLE=' + [string]$job.Title)
    'STAGE=download'
    'FILE='
  ) -join [Environment]::NewLine | Set-Content -LiteralPath $job.ProgressFile -Encoding UTF8 -Force
  $code = New-DownloadScript -Url $job.Url -OutDir $job.Dir -WorkDir $job.WorkDir -Mode $job.Mode -Bb $script:BBDown -Ff $script:Ffmpeg -ProgressFile $job.ProgressFile -Title ([string]$job.Title) -ResultFile $job.ResultFile
  Set-Content -LiteralPath $job.WorkerScript -Value $code -Encoding UTF8
  $psi = New-Object Diagnostics.ProcessStartInfo
  $psi.FileName = 'powershell.exe'
  $psi.Arguments = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + $job.WorkerScript + '"'
  $psi.UseShellExecute = $false
  $psi.CreateNoWindow = $true
  $psi.WorkingDirectory = $job.WorkDir
  $proc = New-Object Diagnostics.Process
  $proc.StartInfo = $psi
  [void]$proc.Start()
  $job.Process = $proc
  $job.Started = $true
  $job.Status = '下载中'
  $job.Progress = 1
  $job.LastProgressAt = Get-Date
}

function Start-QueuedJobs {
  $running = 0
  foreach ($j in @($script:Jobs)) {
    if (-not $j.Started) { continue }
    if ($j.Status -notin '下载中','转MP3中') { continue }
    if ((Test-JobProcessAlive $j) -or ($j.Handle -and -not $j.Handle.IsCompleted)) { $running++ }
  }
  $slots = $script:MaxParallel - $running
  if ($slots -le 0) { return }
  $pending = @($script:Jobs | Where-Object { -not $_.Started -and $_.Status -eq '排队中' } | Sort-Object Id)
  foreach ($j in ($pending | Select-Object -First $slots)) {
    try { Start-JobRunspace $j } catch {
      $j.Status = '失败'
      $j.Error = $_.Exception.Message
      Write-RuntimeLog ("start job fail: " + $_.Exception.Message)
    }
  }
  Refresh-JobList
}

function Get-DeepErrorMessage($ex) {
  $msgs = New-Object System.Collections.Generic.List[string]
  $cur = $ex
  while ($cur) {
    if ($cur.Message -and -not $msgs.Contains($cur.Message)) { [void]$msgs.Add($cur.Message) }
    $cur = $cur.InnerException
  }
  if ($msgs.Count -eq 0) { return '未知错误' }
  # 优先展示最内层真实原因，避免只看到 EndInvoke 外壳
  $inner = $msgs[$msgs.Count - 1]
  if ($inner -match 'EndInvoke' -and $msgs.Count -gt 1) { return $msgs[$msgs.Count - 2] }
  if ($msgs.Count -gt 1 -and $msgs[0] -match 'EndInvoke') { return $inner }
  return $inner
}

function Convert-OneM4aToMp3 {
  param([string]$SourcePath, [string]$FfmpegPath)
  if (-not (Test-Path -LiteralPath $SourcePath)) { return $null }
  if (-not $FfmpegPath -or -not (Test-Path -LiteralPath $FfmpegPath)) { return $null }
  $mp3 = [IO.Path]::ChangeExtension($SourcePath, '.mp3')
  if ((Test-Path -LiteralPath $mp3) -and ((Get-Item -LiteralPath $mp3).Length -gt 1000)) {
    Remove-Item -LiteralPath $SourcePath -Force -EA SilentlyContinue
    return $mp3
  }
  $tmpIn = Join-Path $env:TEMP ('bbdown_fix_' + [guid]::NewGuid().ToString('N') + '.m4a')
  $tmpOut = Join-Path $env:TEMP ('bbdown_fix_' + [guid]::NewGuid().ToString('N') + '.mp3')
  try {
    Copy-Item -LiteralPath $SourcePath -Destination $tmpIn -Force
    $p = Start-Process -FilePath $FfmpegPath -ArgumentList @(
      '-y','-nostats','-loglevel','error',
      '-i', $tmpIn,
      '-vn','-codec:a','libmp3lame','-qscale:a','2',
      $tmpOut
    ) -Wait -PassThru -WindowStyle Hidden
    if (-not (Test-Path -LiteralPath $tmpOut) -or ((Get-Item -LiteralPath $tmpOut).Length -lt 1000)) {
      return $null
    }
    if (Test-Path -LiteralPath $mp3) { Remove-Item -LiteralPath $mp3 -Force -EA SilentlyContinue }
    Move-Item -LiteralPath $tmpOut -Destination $mp3 -Force
    Remove-Item -LiteralPath $SourcePath -Force -EA SilentlyContinue
    return $mp3
  } catch {
    return $null
  } finally {
    Remove-Item -LiteralPath $tmpIn,$tmpOut -Force -EA SilentlyContinue
  }
}

function Convert-LeftoverM4aInDir([string]$Dir) {
  if (-not $Dir -or -not (Test-Path -LiteralPath $Dir)) { return 0 }
  $n = 0
  # 不用 -Filter *.m4a：特殊文件名时可能匹配不到
  Get-ChildItem -LiteralPath $Dir -File -EA SilentlyContinue | Where-Object { $_.Extension -ieq '.m4a' -and $_.Length -gt 1000 } | ForEach-Object {
    $r = Convert-OneM4aToMp3 -SourcePath $_.FullName -FfmpegPath $script:Ffmpeg
    if ($r) { $n++ }
  }
  Get-ChildItem -LiteralPath $Dir -Directory -EA SilentlyContinue | ForEach-Object {
    Remove-EmptyJobDirectory $_.FullName
  }
  return $n
}

function Complete-FinishedJobs {
  $changed = $false
  foreach ($j in @($script:Jobs)) {
    if (-not $j.Started) { continue }
    if ($j.Status -in '完成','失败') { continue }
    if ($j.Finishing) { continue }

    $procDone = $j.Process -and -not (Test-JobProcessAlive $j)
    $handleDone = $j.Handle -and $j.Handle.IsCompleted
    if (-not $procDone -and -not $handleDone) { continue }

    # worker 已退出时优先从磁盘收尾，避免旧 runspace 的 EndInvoke 卡住 UI
    $early = $null
    try { $early = Try-RecoverJobFromDisk $j } catch {}
    if (-not $early) {
      $txtEarly = Read-ProgressText $j.ProgressFile
      if ($txtEarly -match '(?m)^FILE=(.+)$') {
        $f0 = $Matches[1].Trim()
        if ($f0 -and (Test-Path -LiteralPath $f0) -and ((Get-Item -LiteralPath $f0).Length -gt 1000)) { $early = $f0 }
      }
    }
    if ($early) {
      Mark-JobCompleted $j $early
      $changed = $true
      continue
    }

    $j.Finishing = $true
    try {
      $file = ''
      $title = ''
      $endErr = ''
      if ($j.ResultFile -and (Test-Path -LiteralPath $j.ResultFile)) {
        try {
          $rj = Get-Content -LiteralPath $j.ResultFile -Raw -Encoding UTF8 | ConvertFrom-Json
          if ($rj.File) { $file = [string]$rj.File }
          if ($rj.Title) { $title = [string]$rj.Title }
          if (-not $rj.Ok -and $rj.Error) { $endErr = [string]$rj.Error }
        } catch {}
      }
      if (-not $file) { $file = [string]$j.File }
      if (-not $file -or -not (Test-Path -LiteralPath $file) -or ((Get-Item -LiteralPath $file).Length -lt 1000)) {
        $file = Try-RecoverJobFromDisk $j
      }
      if ($file -and (Test-Path -LiteralPath $file) -and ((Get-Item -LiteralPath $file).Length -gt 1000)) {
        $j.Status = '完成'
        $j.Progress = 100
        $j.File = $file
        $j.Error = ''
        if ($title -and -not (Test-WeakTitle $title $j.Url)) { $j.Title = $title }
        elseif (-not $j.Title -or (Test-WeakTitle ([string]$j.Title) $j.Url)) {
          $j.Title = [IO.Path]::GetFileNameWithoutExtension($file)
        }
        Set-Status "完成：$($j.Title)"
        if ($script:Notify) {
          $script:Notify.BalloonTipTitle = '下载完成'
          $tip = Split-Path $file -Leaf
          if ($tip.Length -gt 40) { $tip = $tip.Substring(0, 40) + '…' }
          $script:Notify.BalloonTipText = $tip
          $script:Notify.ShowBalloonTip(3000)
        }
      } elseif ($endErr) {
        throw $endErr
      } else {
        $code = 0
        try { if ($j.Process) { $code = $j.Process.ExitCode } } catch {}
        throw ("任务结束但未找到输出文件(exit=$code)")
      }
    } catch {
      $j.Status = '失败'
      $j.Error = if ($_.Exception -and $_.Exception.Message) { Get-DeepErrorMessage $_.Exception } else { [string]$_ }
      $recovered = $null
      try { $recovered = Try-RecoverJobFromDisk $j } catch {}
      if ($recovered) {
        $j.Status = '完成'
        $j.Progress = 100
        $j.File = $recovered
        $j.Error = ''
        $j.Title = [IO.Path]::GetFileNameWithoutExtension($recovered)
        Set-Status "完成（恢复）：$($j.Title)"
      } else {
        Set-Status "失败：$($j.Title) — $($j.Error)"
      }
    } finally {
      Dispose-JobRunspace $j $false
      $changed = $true
    }
  }
  if ($changed) {
    Refresh-JobList
    Start-QueuedJobs
    $anyRun = @($script:Jobs | Where-Object { $_.Status -in '下载中','转MP3中','排队中' }).Count -gt 0
    $script:Bar.IsIndeterminate = $anyRun
    if (-not $anyRun) { $script:Bar.Value = 100 }
  }
}

function Add-DownloadJob([string]$Mode, [string]$Url, [string]$Title) {
  try {
    $dir = Resolve-DownloadDirectory $script:TxtDir.Text
  } catch {
    Set-Status "无法使用下载目录：$($_.Exception.Message)"
    return
  }
  if (-not (Test-Path $script:BBDown)) {
    [Windows.MessageBox]::Show("找不到 BBDown：`n$($script:BBDown)", '错误') | Out-Null
    return
  }
  $dup = @($script:Jobs | Where-Object {
    $_.Url -eq $Url -and $_.Mode -eq $Mode -and $_.Status -in '排队中','下载中','转MP3中'
  }).Count
  if ($dup -gt 0) {
    Set-Status '已在列表中，跳过重复加入'
    return
  }
  Save-Settings
  $display = $Title
  $cached = Get-CachedTitle $Url
  if ($cached) {
    $display = $cached
  } elseif ((Test-WeakTitle $Title $Url) -and $script:CurrentUrl -eq $Url -and $script:FmtPanel.Children.Count -gt 0) {
    try {
      $sub = $script:FmtPanel.Children[0].Child.Children[0].Children[1].Text
      if ($sub -and $sub -notmatch '^BV') { $display = ($sub -split '  ·  ')[0] }
    } catch {}
  }
  $job = New-JobObject -Title $display -Mode $Mode -Url $Url -Dir $dir
  [void]$script:Jobs.Add($job)
  Refresh-JobList
  Switch-ToListTab
  Set-Status "已加入下载列表：$display"
  $script:Bar.IsIndeterminate = $true
  Start-QueuedJobs
}

function Clear-Formats { $script:FmtPanel.Children.Clear() }

function Add-FormatCard([string]$Title, [string]$Subtitle, [string]$Mode, [string]$Url, [string]$VideoTitle) {
  $border = New-Object Windows.Controls.Border
  $border.Background = [Windows.Media.BrushConverter]::new().ConvertFromString('#FFFFFFFF')
  $border.BorderBrush = [Windows.Media.BrushConverter]::new().ConvertFromString('#FFE5DFD6')
  $border.BorderThickness = 1
  $border.CornerRadius = 8
  $border.Margin = '0,0,0,10'
  $border.Padding = '14'
  $grid = New-Object Windows.Controls.Grid
  $c1 = New-Object Windows.Controls.ColumnDefinition; $c1.Width = [Windows.GridLength]::new(1,'Star')
  $c2 = New-Object Windows.Controls.ColumnDefinition; $c2.Width = [Windows.GridLength]::Auto
  [void]$grid.ColumnDefinitions.Add($c1); [void]$grid.ColumnDefinitions.Add($c2)
  $stack = New-Object Windows.Controls.StackPanel
  $t1 = New-Object Windows.Controls.TextBlock; $t1.Text=$Title; $t1.FontSize=15; $t1.FontWeight='SemiBold'
  $t2 = New-Object Windows.Controls.TextBlock; $t2.Text=$Subtitle; $t2.TextWrapping='Wrap'; $t2.Margin='0,4,0,0'
  $t2.Foreground = [Windows.Media.BrushConverter]::new().ConvertFromString('#FF777777')
  [void]$stack.Children.Add($t1); [void]$stack.Children.Add($t2)
  [Windows.Controls.Grid]::SetColumn($stack,0)
  $btn = New-Object Windows.Controls.Button
  $btn.Content='下载'; $btn.Cursor='Hand'; $btn.MinWidth=88; $btn.Padding='16,8'
  $btn.Foreground='White'; $btn.BorderThickness=0; $btn.VerticalAlignment='Center'
  $btn.Background = [Windows.Media.BrushConverter]::new().ConvertFromString('#FF00A1D6')
  $btn.Tag = @{ Mode=$Mode; Url=$Url; Title=$VideoTitle }
  $btn.Add_Click({
    $tag = $_.Source.Tag
    Add-DownloadJob -Mode $tag.Mode -Url $tag.Url -Title $tag.Title
  })
  [Windows.Controls.Grid]::SetColumn($btn,1)
  [void]$grid.Children.Add($stack); [void]$grid.Children.Add($btn)
  $border.Child = $grid
  [void]$script:FmtPanel.Children.Add($border)
}

function Show-Formats([string]$Url, [string]$Title) {
  Clear-Formats
  $script:CurrentUrl = $Url
  Add-FormatCard 'MP4 视频' $Title 'video' $Url $Title
  Add-FormatCard '音频 MP3' ($Title + '  ·  适合下歌') 'audio' $Url $Title
}

function Apply-UrlAndShowFormats([string]$RawUrl) {
  $url = Get-CleanBilibiliUrl $RawUrl
  if (-not $url) { Set-Status '请粘贴有效的 B 站视频链接'; return }
  $script:TxtUrl.Text = $url
  $script:PendingUrl = $url
  Show-MainWindow
  if ($script:Tabs) { $script:Tabs.SelectedIndex = 0 }
  Save-Settings
  $bv = Get-Bvid $url
  $title = $bv
  $cached = Get-CachedTitle $url
  if ($cached) { $title = $cached }
  Show-Formats $url $title
  Set-Status "已识别 $title ，点 MP4 / MP3 加入下载列表"

  # background resolve real title（最多同时 1 个，避免批量复制时打崩）
  $titleBusy = @(Get-Job -Name 'title_*' -EA SilentlyContinue | Where-Object { $_.State -eq 'Running' }).Count
  if (-not (Get-CachedTitle $url) -and $titleBusy -lt 1) {
    $bb = $script:BBDown; $ff = $script:Ffmpeg; $dir = $script:TxtDir.Text
    Start-Job -Name ("title_" + [guid]::NewGuid().ToString('N')) -ScriptBlock {
      param($Bb,$Ff,$Url,$Dir)
      $outFile = Join-Path $env:TEMP ('bbd_info_' + [guid]::NewGuid().ToString('N') + '.txt')
      $errFile = Join-Path $env:TEMP ('bbd_infoe_' + [guid]::NewGuid().ToString('N') + '.txt')
      try {
        $args = @('-info', $Url, '--work-dir', $Dir)
        if ($Ff -and (Test-Path $Ff)) { $args += @('--ffmpeg-path', $Ff) }
        $argLine = ($args | ForEach-Object { if ($_ -match '[\s"]') { '"' + ($_ -replace '"','\"') + '"' } else { $_ } }) -join ' '
        $psi = New-Object Diagnostics.ProcessStartInfo
        $psi.FileName = 'cmd.exe'
        $psi.Arguments = '/c ""' + $Bb + '" ' + $argLine + ' > "' + $outFile + '" 2> "' + $errFile + '""'
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $p = [Diagnostics.Process]::Start($psi)
        $p.WaitForExit()
        $t = ''
        if (Test-Path -LiteralPath $outFile) { $t += [IO.File]::ReadAllText($outFile, [Text.Encoding]::Default) }
        if (Test-Path -LiteralPath $errFile) { $t += "`n" + [IO.File]::ReadAllText($errFile, [Text.Encoding]::Default) }
        $title = $null
        if ($t -match '视频标题:\s*(.+)') { $title = $Matches[1].Trim() }
        [pscustomobject]@{ Url = $Url; Title = $title }
      } finally {
        Remove-Item -LiteralPath $outFile,$errFile -Force -ErrorAction SilentlyContinue
      }
    } -ArgumentList $bb,$ff,$url,$dir | Out-Null
  }
}

function Receive-TitleJobs {
  Get-Job | Where-Object { $_.State -eq 'Completed' -and $_.Name -like 'title_*' } | ForEach-Object {
    try {
      $raw = @(Receive-Job $_ -ErrorAction SilentlyContinue)
      Remove-Job $_ -Force -ErrorAction SilentlyContinue
      $result = $raw | Where-Object { $_ -and $_.Title } | Select-Object -Last 1
      if (-not $result -or -not $result.Title) { return }
      $url = [string]$result.Url
      $title = [string]$result.Title
      Set-CachedTitle $url $title
      $bv = Get-Bvid $url
      $jobChanged = $false
      foreach ($j in @($script:Jobs)) {
        $same = ($j.Url -eq $url) -or ($bv -and (Get-Bvid $j.Url) -eq $bv)
        if (-not $same) { continue }
        if (-not (Test-WeakTitle ([string]$j.Title) $j.Url) -and $j.Title -eq $title) { continue }
        $j.Title = $title
        $jobChanged = $true
        # 不要写 ProgressFile：会和下载线程抢同一文件，导致卡死/崩溃
      }
      if ($script:CurrentUrl -eq $url -or (($bv) -and (Get-Bvid $script:CurrentUrl) -eq $bv)) {
        Show-Formats $url $title
        Set-Status "已解析标题：$title"
      }
      if ($jobChanged) { Refresh-JobList }
    } catch {
      Remove-Job $_ -Force -ErrorAction SilentlyContinue
    }
  }
}

function Show-Toast([string]$url) {
  Hide-Toast
  $script:LastToastUrl = $url
  $script:LastToastAt = Get-Date
  $script:PendingUrl = $url
  $w = New-Object Windows.Window
  $w.Width=360; $w.Height=120; $w.WindowStyle='None'; $w.AllowsTransparency=$true
  $w.Background='Transparent'; $w.Topmost=$true; $w.ShowInTaskbar=$false; $w.ResizeMode='NoResize'
  $border = New-Object Windows.Controls.Border
  $border.CornerRadius=10; $border.Padding='14'; $border.Cursor='Hand'; $border.Tag=$url
  $border.Background = [Windows.Media.BrushConverter]::new().ConvertFromString('#F2181B1B')
  $sp = New-Object Windows.Controls.StackPanel
  $h = New-Object Windows.Controls.TextBlock
  $h.Text='检测到 B 站链接'; $h.Foreground='White'; $h.FontSize=15; $h.FontWeight='SemiBold'; $h.IsHitTestVisible=$false
  $b = New-Object Windows.Controls.TextBlock
  $b.Text="$url`n点击后显示 MP4 / MP3"; $b.Margin='0,6,0,0'; $b.TextWrapping='Wrap'; $b.FontSize=12
  $b.Foreground=[Windows.Media.BrushConverter]::new().ConvertFromString('#FFDDDDDD'); $b.IsHitTestVisible=$false
  [void]$sp.Children.Add($h); [void]$sp.Children.Add($b)
  $border.Child=$sp; $w.Content=$border
  $va=[Windows.SystemParameters]::WorkArea
  $w.Left=$va.Right-$w.Width-16; $w.Top=$va.Bottom-$w.Height-16
  $border.Add_MouseLeftButtonUp({
    param($s,$e)
    $u = [string]$s.Tag
    if ($script:ToastWindow) { try { $script:ToastWindow.Close() } catch {}; $script:ToastWindow = $null }
    if ($u) { Apply-UrlAndShowFormats $u }
    $e.Handled = $true
  })
  $script:ToastWindow=$w
  [void]$w.Show()
  $t = New-Object Windows.Threading.DispatcherTimer
  $t.Interval = [TimeSpan]::FromSeconds(10)
  $t.Add_Tick({
    $script:ToastCloseTimer.Stop()
    if ($script:ToastWindow) { try { $script:ToastWindow.Close() } catch {}; $script:ToastWindow = $null }
  })
  $script:ToastCloseTimer = $t
  $t.Start()
}

$settings = Get-Settings
if ($settings.Dir -ne $script:DefaultDir) {
  Get-ChildItem -LiteralPath $settings.Dir -Directory -Filter '_job_*' -ErrorAction SilentlyContinue | ForEach-Object {
    Remove-EmptyJobDirectory $_.FullName
  }
}
$fixCount = Convert-LeftoverM4aInDir $script:DefaultDir
if ($settings.DownloadDir -and $settings.DownloadDir -ne $script:DefaultDir) {
  $fixCount += Convert-LeftoverM4aInDir ([string]$settings.DownloadDir)
}
[xml]$xaml = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="BBDown 简易版" Height="620" Width="820"
        MinHeight="520" MinWidth="700"
        WindowStartupLocation="CenterScreen" Background="#FFF7F4F0">
  <DockPanel Margin="16">
    <DockPanel DockPanel.Dock="Top" Margin="0,0,0,10">
      <TextBlock Text="BBDown 简易版" FontSize="22" FontWeight="SemiBold"/>
      <CheckBox x:Name="ChkClip" Content="复制链接时右下角提示" VerticalAlignment="Center" HorizontalAlignment="Right"/>
    </DockPanel>
    <StackPanel DockPanel.Dock="Bottom" Margin="0,10,0,0">
      <ProgressBar x:Name="Bar" Height="8" Minimum="0" Maximum="100" Value="0"/>
      <TextBlock x:Name="TxtStatus" Margin="0,8,0,0" Foreground="#FF555555" Text="就绪"/>
    </StackPanel>
    <TabControl x:Name="Tabs" Background="Transparent" BorderThickness="0">
      <TabItem Header="解析下载" Padding="12,6">
        <DockPanel Margin="0,12,0,0">
          <StackPanel DockPanel.Dock="Top">
            <TextBlock Margin="0,0,0,12" Foreground="#FF666666" TextWrapping="Wrap"
                       Text="粘贴链接后点解析，或点右下角提示。出现 MP4 / MP3 后点下载，可在「下载列表」查看进度。"/>
            <TextBlock Text="视频链接" FontWeight="SemiBold" Margin="0,0,0,6"/>
            <DockPanel Margin="0,0,0,12">
              <Button x:Name="BtnParse" DockPanel.Dock="Right" Content="解析" Margin="8,0,0,0"
                      MinWidth="88" Padding="16,8" Foreground="White" Background="#FF00A1D6" BorderThickness="0" Cursor="Hand"/>
              <TextBox x:Name="TxtUrl" Height="36" VerticalContentAlignment="Center" Padding="10,0" BorderBrush="#FFD9D2C9"/>
            </DockPanel>
            <TextBlock Text="下载目录" FontWeight="SemiBold" Margin="0,0,0,6"/>
            <DockPanel Margin="0,0,0,16">
              <Button x:Name="BtnBrowse" DockPanel.Dock="Right" Content="浏览…" Margin="8,0,0,0"
                      Padding="12,8" Background="#FFEDE8E2" BorderThickness="0" Cursor="Hand"/>
              <TextBox x:Name="TxtDir" Height="36" VerticalContentAlignment="Center" Padding="10,0" BorderBrush="#FFD9D2C9"/>
            </DockPanel>
            <TextBlock Text="可选格式" FontWeight="SemiBold" Margin="0,0,0,8"/>
          </StackPanel>
          <ScrollViewer VerticalScrollBarVisibility="Auto">
            <StackPanel x:Name="FmtPanel"/>
          </ScrollViewer>
        </DockPanel>
      </TabItem>
      <TabItem Header="下载列表" Padding="12,6">
        <DockPanel Margin="0,12,0,0">
          <DockPanel DockPanel.Dock="Top" Margin="0,0,0,10">
            <TextBlock x:Name="TxtListSummary" VerticalAlignment="Center" Foreground="#FF555555" Text="暂无任务"/>
            <StackPanel Orientation="Horizontal" HorizontalAlignment="Right">
              <Button x:Name="BtnOpenDir" Content="打开目录" Margin="0,0,8,0" Padding="12,6" Background="#FFEDE8E2" BorderThickness="0" Cursor="Hand"/>
              <Button x:Name="BtnClearDone" Content="清除已完成" Padding="12,6" Background="#FFEDE8E2" BorderThickness="0" Cursor="Hand"/>
            </StackPanel>
          </DockPanel>
          <ListBox x:Name="LstJobs" BorderBrush="#FFE5DFD6" Background="#FFFFFFFF"/>
        </DockPanel>
      </TabItem>
    </TabControl>
  </DockPanel>
</Window>
"@

$window = [Windows.Markup.XamlReader]::Load((New-Object Xml.XmlNodeReader $xaml))
$script:Window = $window
$script:Tabs = $window.FindName('Tabs')
$script:TxtUrl = $window.FindName('TxtUrl')
$script:TxtDir = $window.FindName('TxtDir')
$script:BtnParse = $window.FindName('BtnParse')
$script:BtnBrowse = $window.FindName('BtnBrowse')
$script:FmtPanel = $window.FindName('FmtPanel')
$script:Bar = $window.FindName('Bar')
$script:TxtStatus = $window.FindName('TxtStatus')
$script:ChkClip = $window.FindName('ChkClip')
$script:LstJobs = $window.FindName('LstJobs')
$script:TxtListSummary = $window.FindName('TxtListSummary')
$script:BtnOpenDir = $window.FindName('BtnOpenDir')
$script:BtnClearDone = $window.FindName('BtnClearDone')
$script:TxtDir.Text = $settings.Dir
$script:ChkClip.IsChecked = $settings.Watch

$script:BtnBrowse.Add_Click({
  $dlg = New-Object Windows.Forms.FolderBrowserDialog
  $dlg.Description = '选择下载目录'
  if (Test-Path $script:TxtDir.Text) { $dlg.SelectedPath = $script:TxtDir.Text }
  if ($dlg.ShowDialog() -eq 'OK') {
    $script:TxtDir.Text = $dlg.SelectedPath
    Save-Settings
    Set-Status "下载目录：$($dlg.SelectedPath)"
  }
})
$script:BtnParse.Add_Click({ Apply-UrlAndShowFormats $script:TxtUrl.Text })
$script:ChkClip.Add_Click({ Save-Settings })
function Open-DownloadDirectory {
  try {
    $dir = Resolve-DownloadDirectory $script:TxtDir.Text
    Start-Process explorer.exe -ArgumentList ('"{0}"' -f $dir)
  } catch {
    Set-Status "无法打开下载目录：$($_.Exception.Message)"
  }
}
$script:BtnOpenDir.Add_Click({ Open-DownloadDirectory })
$script:BtnClearDone.Add_Click({
  $keep = @($script:Jobs | Where-Object { $_.Status -notin '完成','失败' })
  $script:Jobs.Clear()
  foreach ($k in $keep) { [void]$script:Jobs.Add($k) }
  Refresh-JobList
})
$script:LstJobs.Add_MouseDoubleClick({
  $item = $script:LstJobs.SelectedItem
  if ($item -and $item.Tag -and $item.Tag.File -and (Test-Path -LiteralPath $item.Tag.File)) {
    Start-Process explorer.exe "/select,`"$($item.Tag.File)`""
  } else {
    Open-DownloadDirectory
  }
})

# tray
$script:Notify = New-Object Windows.Forms.NotifyIcon
$script:Notify.Text = 'BBDown 简易版'
try { $script:Notify.Icon = [Drawing.Icon]::ExtractAssociatedIcon($script:BBDown) }
catch { $script:Notify.Icon = [Drawing.SystemIcons]::Application }
$script:Notify.Visible = $true
$menu = New-Object Windows.Forms.ContextMenuStrip
[void]$menu.Items.Add('打开主窗口').Add_Click({ Show-MainWindow })
[void]$menu.Items.Add('退出').Add_Click({
  $script:ReallyQuit = $true
  Save-Settings
  Hide-Toast
  if ($script:PollTimer) { $script:PollTimer.Stop() }
  $script:Notify.Visible = $false
  $script:Notify.Dispose()
  $window.Close()
})
$script:Notify.ContextMenuStrip = $menu
$script:Notify.Add_DoubleClick({ Show-MainWindow })

$window.Add_Closing({
  param($s,$e)
  if (-not $script:ReallyQuit) {
    $e.Cancel = $true
    Save-Settings
    $window.Hide()
    Set-Status '已挂到托盘'
  } else {
    Hide-Toast
    if ($script:PollTimer) { $script:PollTimer.Stop() }
  }
})

# clipboard
$clipTimer = New-Object Windows.Threading.DispatcherTimer
$clipTimer.Interval = [TimeSpan]::FromMilliseconds(700)
$clipTimer.Add_Tick({
  if (-not $script:ChkClip.IsChecked) { return }
  try {
    $text = $null
    try { if ([Windows.Forms.Clipboard]::ContainsText()) { $text = [Windows.Forms.Clipboard]::GetText() } } catch {
      if ([Windows.Clipboard]::ContainsText()) { $text = [Windows.Clipboard]::GetText() }
    }
    if ([string]::IsNullOrWhiteSpace($text) -or $text -eq $script:LastClip) { return }
    $script:LastClip = $text
    $url = Get-CleanBilibiliUrl $text
    if (-not $url) { return }
    if ($url -eq $script:LastToastUrl -and ((Get-Date) - $script:LastToastAt).TotalSeconds -lt 12) { return }
    # 模拟用户：复制链接后点提示并选 MP3（测试模式少做 UI 刷新，避免拖崩）
    if (Test-Path -LiteralPath $script:FlowTestFlag) {
      $script:LastToastUrl = $url
      $script:LastToastAt = Get-Date
      Hide-Toast
      $t = Get-CachedTitle $url
      if (-not $t) { $t = Get-Bvid $url }
      Add-DownloadJob -Mode 'audio' -Url $url -Title $t
      Add-Content -LiteralPath $script:FlowTestAdded -Value $url -Encoding UTF8
      Write-RuntimeLog ("flow_test add " + $url)
      Write-FlowTestStatus
    } else {
      Show-Toast $url
    }
  } catch {
    Write-RuntimeLog ("clipboard: " + $_.Exception.Message)
  }
})
$clipTimer.Start()

# poll download jobs
$script:PollTimer = New-Object Windows.Threading.DispatcherTimer
$script:PollTimer.Interval = [TimeSpan]::FromMilliseconds(400)
$script:PollTimer.Add_Tick({
  try {
    Receive-TitleJobs
    Sync-JobTitlesFromCache
    Update-RunningJobProgress
    # 先收尾已有成品，再 EndInvoke，再拉排队——避免名额被僵尸任务占死
    Watch-StuckJobs
    Complete-FinishedJobs
    Start-QueuedJobs
    Write-FlowTestStatus
  } catch {
    Write-RuntimeLog ("poll: " + $_.Exception.Message)
  }
})
$script:PollTimer.Start()

try {
  [System.Windows.Threading.Dispatcher]::CurrentDispatcher.add_UnhandledException({
    param($sender, $e)
    try { Write-RuntimeLog ("dispatcher: " + $e.Exception.Message) } catch {}
    try { $e.Handled = $true } catch {}
  })
} catch {}

Refresh-JobList
if ($fixCount -gt 0) {
  Set-Status "就绪：已自动补转 $fixCount 首未完成的 MP3"
} else {
  Set-Status '就绪：可一次加入多首，超出同时下载数的会自动排队'
}
try {
  [void]$window.ShowDialog()
} catch {
  Write-RuntimeLog ("ShowDialog: " + $_.Exception.Message)
  $_ | Out-File (Join-Path $script:AppDir 'gui\launch.log') -Encoding utf8
}

Hide-Toast
if ($script:PollTimer) { $script:PollTimer.Stop() }
if ($script:Notify) { $script:Notify.Visible=$false; $script:Notify.Dispose() }
} finally {
  $script:InstanceLock.Dispose()
}
