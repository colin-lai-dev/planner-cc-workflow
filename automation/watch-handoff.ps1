# Multi-project handoff watcher.
# Projects come from projects.json (name, root, rcTitle). For each project, a FileSystemWatcher on
# <root>\private\handoff\ triggers a readiness check 3 s after the first event (debounce);
# a 30 s poll catches anything missed.
# Runs ready instructions with `claude -p` (unattended), ONE AT A TIME ACROSS ALL PROJECTS:
# project order in projects.json first, then the lowest number.
# Remote Control (manual mode) pauses only the project it belongs to.
# Stop: create STOP next to this script, or close the window.
# Reload: create RELOAD next to this script; when no run is active the watcher restarts itself
# (a new PowerShell process loads the latest script and projects.json, the old one exits).
# This file must stay UTF-8 *with BOM* so Windows PowerShell 5.1 reads the Chinese strings.

param(
    [int]$PollSec = 30,
    [int]$DebounceSec = 3,
    [int]$HeartbeatMin = 10,
    [switch]$Once,                   # one check (running whatever is ready), then exit; for testing
    [switch]$DryRun,                 # print what would be triggered (which project, which file), start nothing, exit
    [switch]$IgnoreRemoteControl,    # testing only: never pause for Remote Control
    [string]$SimulateRemoteControl,  # testing only: comma-separated project names treated as in Remote Control ('none' = no project)
    [string]$ProjectsFile = (Join-Path $PSScriptRoot 'projects.json'),
    [string]$StateDir = $PSScriptRoot  # holds run.lock, STOP, RELOAD, logs\
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [Text.Encoding]::UTF8
if (-not $DryRun) { try { $Host.UI.RawUI.WindowTitle = 'CC Handoff Watcher' } catch {} }

$Utf8NoBom   = New-Object Text.UTF8Encoding($false)
$LogDir      = Join-Path $StateDir 'logs'
$LockFile    = Join-Path $StateDir 'run.lock'
$StopFile    = Join-Path $StateDir 'STOP'
$ReloadFile  = Join-Path $StateDir 'RELOAD'
$WatcherLog  = Join-Path $LogDir 'watcher.log'
$ReadyMarker = '<!-- handoff-ready -->'
$Simulating  = $PSBoundParameters.ContainsKey('SimulateRemoteControl')

if (-not $DryRun) { New-Item -ItemType Directory -Force -Path $LogDir | Out-Null }

function Write-Status([string]$proj, [string]$msg) {
    # Every line carries a project name; 'all' = not tied to one project.
    $line = '[{0}] [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $proj, $msg
    Write-Host $line
    if (-not $DryRun) { [IO.File]::AppendAllText($WatcherLog, $line + "`r`n", $Utf8NoBom) }
}

# --- projects ---
function Get-Projects {
    $raw = [IO.File]::ReadAllText($ProjectsFile, [Text.Encoding]::UTF8)
    # PS 5.1 emits a JSON array as ONE pipeline object, so assign first and let foreach enumerate it.
    $parsed = ConvertFrom-Json $raw
    $seen = @{}
    $out = @()
    foreach ($p in $parsed) {
        if (-not $p.name -or -not $p.root) { throw "projects.json: every entry needs name and root" }
        if ($seen.ContainsKey($p.name)) { throw "projects.json: duplicate name '$($p.name)'" }
        $seen[$p.name] = $true
        $root = [Environment]::ExpandEnvironmentVariables([string]$p.root).TrimEnd('\')
        $out += [pscustomobject]@{
            Name       = [string]$p.name
            Root       = $root
            HandoffDir = Join-Path $root 'private\handoff'
            RcTitle    = [string]$p.rcTitle
        }
    }
    return ,$out
}

$Projects = Get-Projects

# --- handoff files ---
function Read-Lines([string]$path) {
    $text = [IO.File]::ReadAllText($path, [Text.Encoding]::UTF8)
    return ,($text -split "`r?`n")
}

function Get-StatusLine([string]$path) {
    $lines = Read-Lines $path
    if ($lines.Count -lt 2) { return '' }
    return $lines[1].Trim()
}

function Test-Ready([string]$path) {
    # Ready = second line exactly "狀態：待執行" AND last non-empty line is the marker.
    # Drafts ("狀態：草稿（等 Colin 確認）") never match.
    $lines = Read-Lines $path
    if ($lines.Count -lt 2) { return $false }
    if ($lines[1].Trim() -ne '狀態：待執行') { return $false }
    $last = ($lines | Where-Object { $_.Trim() -ne '' } | Select-Object -Last 1)
    return ($null -ne $last -and $last.Trim() -eq $ReadyMarker)
}

function Set-StatusLine([string]$path, [string]$newStatus) {
    # Replace only the second line; keep everything else as is (UTF-8, no BOM).
    $text = [IO.File]::ReadAllText($path, [Text.Encoding]::UTF8)
    $m = [regex]::Match($text, '^([^\n]*\n)([^\r\n]*)')
    if (-not $m.Success) { return }
    $updated = $text.Substring(0, $m.Groups[2].Index) + $newStatus + $text.Substring($m.Groups[2].Index + $m.Groups[2].Length)
    [IO.File]::WriteAllText($path, $updated, $Utf8NoBom)
}

$script:MissingDirLogged = @{}

function Get-ReadyFiles($proj) {
    if (-not (Test-Path $proj.HandoffDir)) {
        if (-not $script:MissingDirLogged.ContainsKey($proj.Name)) {
            $script:MissingDirLogged[$proj.Name] = $true
            Write-Status $proj.Name "找不到 $($proj.HandoffDir)，略過這個專案。"
        }
        return @()
    }
    $files = Get-ChildItem -Path $proj.HandoffDir -Filter '*.md' -File |
        Where-Object { $_.Name -match '^\d{3}-.+\.md$' } | Sort-Object Name
    return @($files | Where-Object { Test-Ready $_.FullName })
}

# --- global lock ---
function Get-LockState([switch]$NoClean) {
    # Returns 'none', 'held' or 'stale' (stale locks are removed unless -NoClean).
    if (-not (Test-Path $LockFile)) { return 'none' }
    $content = [IO.File]::ReadAllText($LockFile)
    $pidValue = 0
    if ($content -match 'pid=(\d+)') { $pidValue = [int]$Matches[1] }
    if ($pidValue -gt 0 -and (Get-Process -Id $pidValue -ErrorAction SilentlyContinue)) { return 'held' }
    if (-not $NoClean) {
        Write-Status 'all' ("過期鎖檔（PID {0} 不存在），已清除。內容：{1}" -f $pidValue, ($content -replace "`r?`n", ' '))
        Remove-Item $LockFile -Force
    }
    return 'stale'
}

function Get-LockSummary {
    if (-not (Test-Path $LockFile)) { return '' }
    return ([IO.File]::ReadAllText($LockFile) -replace "`r?`n", ' ').Trim()
}

# --- Remote Control detection (per project) ---
$cwdReader = @'
using System;
using System.Runtime.InteropServices;
using System.Text;
public static class HandoffProcCwd {
    [StructLayout(LayoutKind.Sequential)]
    struct PBI { public IntPtr ExitStatus; public IntPtr PebBaseAddress; public IntPtr AffinityMask;
                 public IntPtr BasePriority; public IntPtr UniqueProcessId; public IntPtr InheritedFromUniqueProcessId; }
    [DllImport("ntdll.dll")] static extern int NtQueryInformationProcess(IntPtr h, int cls, ref PBI pbi, int len, out int ret);
    [DllImport("kernel32.dll")] static extern IntPtr OpenProcess(int access, bool inherit, int pid);
    [DllImport("kernel32.dll")] static extern bool ReadProcessMemory(IntPtr h, IntPtr addr, byte[] buf, IntPtr size, out IntPtr read);
    [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr h);
    // Current directory of a 64-bit process (PEB -> ProcessParameters -> CurrentDirectory.DosPath); null on failure.
    public static string Get(int pid) {
        if (IntPtr.Size != 8) return null;
        IntPtr h = OpenProcess(0x0410, false, pid);  // PROCESS_QUERY_INFORMATION | PROCESS_VM_READ
        if (h == IntPtr.Zero) return null;
        try {
            PBI pbi = new PBI(); int ret; IntPtr rd;
            if (NtQueryInformationProcess(h, 0, ref pbi, Marshal.SizeOf(typeof(PBI)), out ret) != 0) return null;
            byte[] p8 = new byte[8];
            if (!ReadProcessMemory(h, IntPtr.Add(pbi.PebBaseAddress, 0x20), p8, (IntPtr)8, out rd)) return null;
            IntPtr pp = (IntPtr)BitConverter.ToInt64(p8, 0);
            byte[] us = new byte[16];
            if (!ReadProcessMemory(h, IntPtr.Add(pp, 0x38), us, (IntPtr)16, out rd)) return null;
            int len = BitConverter.ToUInt16(us, 0);
            IntPtr buf = (IntPtr)BitConverter.ToInt64(us, 8);
            if (len == 0 || len > 4096) return null;
            byte[] s = new byte[len];
            if (!ReadProcessMemory(h, buf, s, (IntPtr)len, out rd)) return null;
            return Encoding.Unicode.GetString(s);
        } finally { CloseHandle(h); }
    }
}
'@

function Get-ProcessCwd([int]$procId) {
    try {
        if (-not ('HandoffProcCwd' -as [type])) { Add-Type -TypeDefinition $cwdReader -Language CSharp }
        return [HandoffProcCwd]::Get($procId)
    } catch { return $null }
}

function Test-UnderRoot([string]$path, [string]$root) {
    $p = $path.TrimEnd('\')
    return ($p -ieq $root -or $p.StartsWith($root + '\', [StringComparison]::OrdinalIgnoreCase))
}

function Get-RcPaused {
    # Returns a hashtable: project name -> reason, only for projects that must pause.
    $paused = @{}
    if ($Simulating) {
        foreach ($n in ($SimulateRemoteControl -split ',')) {
            $n = $n.Trim()
            if ($n -and $n -ne 'none' -and ($Projects | Where-Object { $_.Name -eq $n })) { $paused[$n] = '模擬（-SimulateRemoteControl）' }
        }
        return $paused
    }
    if ($IgnoreRemoteControl) { return $paused }

    # 1) window titles (start-remote-control.bat opens a window titled rcTitle)
    $wins = @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.MainWindowTitle })
    foreach ($p in $Projects) {
        if (-not $p.RcTitle) { continue }
        $hit = @($wins | Where-Object { $_.MainWindowTitle -like "$($p.RcTitle)*" })
        if ($hit.Count -gt 0) { $paused[$p.Name] = "視窗「$($p.RcTitle)」" }
    }
    # 2) `claude remote-control` processes, attributed by their working directory
    #    (claude may overwrite the window title, so titles alone are not enough)
    $rc = @(Get-CimInstance Win32_Process -Filter "Name='claude.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -match '\sremote-control(\s|$)' })
    foreach ($r in $rc) {
        $cwd = Get-ProcessCwd ([int]$r.ProcessId)
        if (-not $cwd) {
            # cannot tell which project: be conservative and pause every project
            foreach ($p in $Projects) {
                if (-not $paused.ContainsKey($p.Name)) { $paused[$p.Name] = "remote-control 程序 PID $($r.ProcessId)（讀不到工作目錄，保守起見暫停所有專案）" }
            }
            continue
        }
        foreach ($p in $Projects) {
            if ((Test-UnderRoot $cwd $p.Root) -and -not $paused.ContainsKey($p.Name)) {
                $paused[$p.Name] = "remote-control 程序 PID $($r.ProcessId)（$($cwd.TrimEnd('\'))）"
            }
        }
    }
    return $paused
}

# --- notifications ---
function Show-Notification([string]$title, [string]$body) {
    # Always-visible popup in its own process: toasts can be silenced by Windows settings.
    try {
        $q = { param($t) "'" + ($t -replace "'", "''") + "'" }
        $cmd = "(New-Object -ComObject WScript.Shell).Popup(" + (& $q $body) + ", 0, " + (& $q $title) + ", 0x11040) | Out-Null"
        $enc = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($cmd))
        Start-Process powershell.exe -WindowStyle Hidden -ArgumentList '-NoProfile', '-EncodedCommand', $enc
        Write-Status 'all' "已跳出提醒視窗：$title"
    } catch { Write-Status 'all' "提醒視窗失敗：$($_.Exception.Message)" }
    [Console]::Beep(880, 200)
    try {
        [void][Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime]
        [void][Windows.Data.Xml.Dom.XmlDocument, Windows.Data.Xml.Dom.XmlDocument, ContentType = WindowsRuntime]
        $esc = { param($s) [Security.SecurityElement]::Escape($s) }
        $xml = New-Object Windows.Data.Xml.Dom.XmlDocument
        $xml.LoadXml("<toast><visual><binding template=`"ToastGeneric`"><text>$(& $esc $title)</text><text>$(& $esc $body)</text></binding></visual></toast>")
        $appId = '{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\WindowsPowerShell\v1.0\powershell.exe'
        [Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier($appId).Show(
            [Windows.UI.Notifications.ToastNotification]::new($xml))
        return
    } catch {}
    try {
        Add-Type -AssemblyName System.Windows.Forms
        $icon = New-Object System.Windows.Forms.NotifyIcon
        $icon.Icon = [System.Drawing.SystemIcons]::Information
        $icon.Visible = $true
        $icon.ShowBalloonTip(10000, $title, $body, 'Info')
        Start-Sleep -Seconds 6
        $icon.Dispose()
    } catch {
        Write-Status 'all' "（無法顯示系統通知）$title - $body"
    }
}

# --- private GitHub backup (sync_github.py) ---
function Invoke-GithubSync {
    # Never lets a backup problem stop the watcher.
    try {
        $syncFile = Join-Path $PSScriptRoot 'sync_github.py'
        if (-not (Test-Path $syncFile)) { return }
        $log = Join-Path $LogDir 'github-sync.log'
        $proc = Start-Process -FilePath 'cmd.exe' -ArgumentList "/d /c python `"$syncFile`" > `"$log`" 2>&1" -WorkingDirectory $PSScriptRoot -NoNewWindow -PassThru
        $null = $proc.Handle
        if (-not $proc.WaitForExit(3300000)) {
            & taskkill.exe /T /F /PID $proc.Id | Out-Null
            Write-Status 'all' '備份逾時，下次會接著上傳。'
            return
        }
        $code = $proc.ExitCode
        $text = [IO.File]::ReadAllText($log, [Text.Encoding]::UTF8).Trim()
        $line = @($text -split "`r?`n")[-1]
        Write-Status 'all' "$($line)（exit $($code)）"
        if ($code -eq 20 -or $line -like '已建立*') { Show-Notification 'GitHub 備份' $line }
    } catch { Write-Status 'all' "備份錯誤：$($_.Exception.Message)" }
}

# --- usage limit: wait for the reset, then go on by itself ---
$script:PausedUntil = [DateTime]::MinValue

function Get-LimitReset([string]$text, [DateTime]$now) {
    # "You've hit your 5-hour limit · resets 1am (Asia/Taipei)" -> when to go on; $null = no limit in the text.
    if ($text -notmatch "(?i)(hit|reached) your [^\r\n]{0,40}limit") { return $null }
    $fallback = $now.AddMinutes(30)
    $m = [regex]::Match($text, '(?i)resets\s+(?:([A-Za-z]{3})[a-z]*\s+(\d{1,2})(?:,?\s*(?:at\s+)?|\s+))?(\d{1,2})(?::(\d{2}))?\s*(am|pm)')
    if (-not $m.Success) { return $fallback }
    $hour = [int]$m.Groups[3].Value % 12
    if ($m.Groups[5].Value -ieq 'pm') { $hour += 12 }
    $minute = 0
    if ($m.Groups[4].Success) { $minute = [int]$m.Groups[4].Value }
    try {
        if ($m.Groups[1].Success) {
            $month = 1 + [Array]::IndexOf(@('jan', 'feb', 'mar', 'apr', 'may', 'jun', 'jul', 'aug', 'sep', 'oct', 'nov', 'dec'), $m.Groups[1].Value.ToLowerInvariant())
            if ($month -lt 1) { return $fallback }
            $at = New-Object DateTime $now.Year, $month, ([int]$m.Groups[2].Value), $hour, $minute, 0
            if ($at -lt $now.AddDays(-1)) { $at = $at.AddYears(1) }
            if ($at -gt $now.AddDays(8)) { return $fallback }
        } else {
            $at = $now.Date.AddHours($hour).AddMinutes($minute)
            if ($at -lt $now.AddMinutes(-5)) { $at = $at.AddDays(1) }
            if ($at -gt $now.AddHours(6)) { return $fallback }
        }
    } catch { return $fallback }
    if ($at -lt $now) { $at = $now }
    return $at.AddMinutes(2)
}

function Reset-ForRetry([string]$path) {
    # Ready again, with a note for the next run; the marker must be the last line.
    $text = [IO.File]::ReadAllText($path, [Text.Encoding]::UTF8).Replace($ReadyMarker, '').TrimEnd()
    if ($text -notmatch '(?m)^## 執行進度') { $text += "`n`n## 執行進度" }
    $text += "`n`n- 【監看程式，$(Get-Date -Format 'yyyy-MM-dd HH:mm')】碰到用量上限而中斷，重置後自動接續。不要重頭來：先看 git status 與上面的執行進度，未 commit 的成果先確認可編譯再接著做。`n`n$ReadyMarker`n"
    $tmp = Join-Path (Split-Path $path -Parent) ('.' + (Split-Path $path -Leaf).Substring(0, 3) + '.retry.tmp')
    [IO.File]::WriteAllText($tmp, $text, $Utf8NoBom)
    Set-StatusLine $tmp '狀態：待執行'
    Move-Item -LiteralPath $tmp -Destination $path -Force
}

# --- running one instruction ---
function Invoke-Handoff($proj, [IO.FileInfo]$file) {
    $num = $file.Name.Substring(0, 3)
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $logName = "$stamp-$($proj.Name)-$num.log"
    $log = Join-Path $LogDir $logName
    $prompt = "接手：執行 private/handoff/$($file.Name)，依 CLAUDE.md 的交接狀態協定與無人值守規則。這是監看程式啟動的無人值守 run（狀態寫「自動」），沒有人能按同意。"

    # cmd.exe redirection keeps claude's raw UTF-8 output in the log.
    $cmdLine = "/d /c claude -p `"$prompt`" --permission-mode auto > `"$log`" 2>&1"
    $proc = Start-Process -FilePath 'cmd.exe' -ArgumentList $cmdLine -WorkingDirectory $proj.Root -NoNewWindow -PassThru
    $null = $proc.Handle   # cache the handle so ExitCode is available after exit
    $lockText = "pid=$($proc.Id)`r`nstarted=$(Get-Date -Format 's')`r`nproject=$($proj.Name)`r`nhandoff=$($file.Name)`r`n"
    [IO.File]::WriteAllText($LockFile, $lockText, $Utf8NoBom)
    Write-Status $proj.Name "觸發 $($file.Name)（PID $($proc.Id)）→ log: logs\$logName"
    try {
        $proc.WaitForExit()
        $exitCode = $proc.ExitCode
    } finally {
        Remove-Item $LockFile -Force -ErrorAction SilentlyContinue
    }

    $status = Get-StatusLine $file.FullName
    if ($status -like '狀態：待執行*' -or $status -like '狀態：執行中*') {
        $tail = ''
        try { $tail = [IO.File]::ReadAllText($log, [Text.Encoding]::UTF8) } catch {}
        if ($tail.Length -gt 2000) { $tail = $tail.Substring($tail.Length - 2000) }
        $until = Get-LimitReset $tail (Get-Date)
        if ($exitCode -ne 0 -and $null -ne $until) {
            Reset-ForRetry $file.FullName
            $script:PausedUntil = $until
            Write-Status $proj.Name "用量到上限：$($file.Name) 先停下，$($until.ToString('MM-dd HH:mm')) 自動接著做。"
            Show-Notification "用量到上限，$($until.ToString('HH:mm')) 會自動繼續" "$($file.Name)`r`n不用做任何事，電腦開著就好。"
            return
        }
        Set-StatusLine $file.FullName '狀態：失敗（自動執行中斷，見 log）'
        $status = Get-StatusLine $file.FullName
    }
    Write-Status $proj.Name "結束 $($file.Name)（exit $exitCode）→ $status"
    # Tell Colin whether more work follows, so that the last popup of a series is recognizable.
    $left = 0
    foreach ($p in $Projects) { $left += @(Get-ReadyFiles $p).Count }
    $topic = ([IO.File]::ReadAllText($file.FullName, [Text.Encoding]::UTF8) -split "`r?`n")[0].TrimStart('#', ' ', [char]0xFEFF)
    if ($status -notlike '狀態：已完成*') { $head = '需要看一下' }
    elseif ($left -gt 0) { $head = "完成一項，還有 $($left) 項會自動接著做" }
    else { $head = '全部做完了，可以去找 Claude 看成果' }
    Show-Notification $head "$($topic)`r`n$($status)"
    Invoke-GithubSync
}

# --- one readiness check across all projects ---
$script:KnownReady = @{}   # "project/file" -> $true
$script:RcState = @{}      # project -> reason (only paused projects)

function Get-Candidates([hashtable]$paused) {
    # Ordered: project order in projects.json, then file number. Paused projects are skipped.
    $all = @()
    foreach ($p in $Projects) {
        foreach ($f in (Get-ReadyFiles $p)) {
            $all += [pscustomobject]@{ Project = $p; File = $f; Key = "$($p.Name)/$($f.Name)"; Paused = $paused.ContainsKey($p.Name) }
        }
    }
    return ,$all
}

function Update-RcState([hashtable]$paused) {
    foreach ($p in $Projects) {
        $now = $paused[$p.Name]
        $before = $script:RcState[$p.Name]
        if ($now -and -not $before) { Write-Status $p.Name "偵測到 Remote Control（$now）：只暫停這個專案的觸發，其他專案照常。" }
        elseif (-not $now -and $before) { Write-Status $p.Name 'Remote Control 已結束：恢復自動觸發。' }
    }
    $script:RcState = $paused
}

function Invoke-Check {
    # Runs ready instructions one by one (global, across projects) until none is runnable.
    while ($true) {
        if ((Get-Date) -lt $script:PausedUntil) { return }
        $paused = Get-RcPaused
        Update-RcState $paused
        $cands = Get-Candidates $paused
        foreach ($c in $cands) {
            if (-not $script:KnownReady.ContainsKey($c.Key)) {
                $suffix = if ($c.Paused) { '（此專案在 Remote Control 中，暫不觸發）' } else { '' }
                Write-Status $c.Project.Name "找到就緒的指示：$($c.File.Name)$suffix"
            }
        }
        $script:KnownReady = @{}
        foreach ($c in $cands) { $script:KnownReady[$c.Key] = $true }

        $next = @($cands | Where-Object { -not $_.Paused }) | Select-Object -First 1
        if (-not $next) { return }
        if ((Get-LockState) -eq 'held') { return }
        Invoke-Handoff $next.Project $next.File
        $script:KnownReady.Remove($next.Key)
        # loop: check every project again right away after a run
    }
}

function Invoke-DryRun {
    Write-Status 'all' ("DryRun：projects={0}；state={1}" -f $ProjectsFile, $StateDir)
    $paused = Get-RcPaused
    $lock = Get-LockState -NoClean
    $cands = Get-Candidates $paused
    foreach ($p in $Projects) {
        $mine = @($cands | Where-Object { $_.Project.Name -eq $p.Name } | ForEach-Object { $_.File.Name })
        $rcText = if ($paused.ContainsKey($p.Name)) { "Remote Control：是（$($paused[$p.Name])）→ 暫停" } else { 'Remote Control：否' }
        $readyText = if ($mine.Count) { $mine -join ', ' } else { '（無）' }
        Write-Status $p.Name "$rcText；就緒：$readyText"
    }
    $plan = @($cands | Where-Object { -not $_.Paused } | ForEach-Object { $_.Key })
    switch ($lock) {
        'held'  { Write-Status 'all' "全域鎖：被佔用（$(Get-LockSummary)）" }
        'stale' { Write-Status 'all' "全域鎖：過期（$(Get-LockSummary)）→ 實際執行時會清除" }
        default { Write-Status 'all' '全域鎖：無' }
    }
    if ($plan.Count -eq 0) {
        Write-Status 'all' '結果：沒有可觸發的指示。'
    } elseif ($lock -eq 'held') {
        Write-Status 'all' "結果：鎖被佔用，本次不觸發；鎖釋放後依序：$($plan -join ' → ')"
    } else {
        Write-Status 'all' "結果：會觸發 $($plan[0])"
        if ($plan.Count -gt 1) { Write-Status 'all' "之後（每個 run 結束後重新檢查）依序：$(($plan | Select-Object -Skip 1) -join ' → ')" }
    }
}

if ($DryRun) { Invoke-DryRun; return }

# --- self reload ---
function Start-Reload {
    $argList = @('-NoExit', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$PSCommandPath`"",
        '-PollSec', $PollSec, '-DebounceSec', $DebounceSec, '-HeartbeatMin', $HeartbeatMin,
        '-ProjectsFile', "`"$ProjectsFile`"", '-StateDir', "`"$StateDir`"")
    if ($IgnoreRemoteControl) { $argList += '-IgnoreRemoteControl' }
    if ($Simulating) { $argList += @('-SimulateRemoteControl', "`"$SimulateRemoteControl`"") }
    $p = Start-Process -FilePath 'powershell.exe' -ArgumentList $argList -WindowStyle Minimized -PassThru
    Write-Status 'all' "已啟動新的監看程式（PID $($p.Id)），舊的（PID $PID）結束。"
}

if (Test-Path $ReloadFile) {
    Remove-Item $ReloadFile -Force
    Write-Status 'all' '啟動時發現 RELOAD：本程序已是最新版本，已刪除 RELOAD。'
}

# --- file system events (one watcher per project) ---
$watchers = @()
$sourceIds = @()
foreach ($p in $Projects) {
    if (-not (Test-Path $p.HandoffDir)) {
        $script:MissingDirLogged[$p.Name] = $true
        Write-Status $p.Name "找不到 $($p.HandoffDir)，不監看這個專案（修好後建立 RELOAD 重新載入）。"
        continue
    }
    $fsw = New-Object IO.FileSystemWatcher $p.HandoffDir
    # '*' rather than '*.md': the planner writes a temp file and renames it, and we want every
    # such event; Invoke-Check does the real filtering.
    $fsw.Filter = '*'
    $fsw.IncludeSubdirectories = $false
    $fsw.NotifyFilter = [IO.NotifyFilters]'FileName, LastWrite, Size'
    foreach ($evName in 'Created', 'Changed', 'Renamed') {
        $sid = "Handoff-$($p.Name)-$evName"
        $null = Register-ObjectEvent $fsw $evName -SourceIdentifier $sid
        $sourceIds += $sid
    }
    $fsw.EnableRaisingEvents = $true
    $watchers += $fsw
    Write-Status $p.Name "監看 $($p.HandoffDir)（Remote Control 視窗標題：$($p.RcTitle)）"
}

function Clear-FsEvents {
    Get-Event -ErrorAction SilentlyContinue |
        Where-Object { $_.SourceIdentifier -like 'Handoff-*' } | Remove-Event -ErrorAction SilentlyContinue
}

Write-Status 'all' ("監看開始：{0} 個專案（PID {1}；事件觸發＋每 {2} 秒備援輪詢；建立 STOP 即停止、RELOAD 即重新載入）" -f $Projects.Count, $PID, $PollSec)
$script:Reloading = $false
if ((Get-LockState) -ne 'held') { Invoke-GithubSync }
try {
    $lastCheck = [DateTime]::MinValue
    $lastBeat = Get-Date
    $pendingAt = $null
    while ($true) {
        if (Test-Path $StopFile) {
            Remove-Item $StopFile -Force
            Write-Status 'all' '偵測到 STOP 檔案，監看結束（已刪除 STOP，下次可直接啟動）。'
            break
        }
        if ((Test-Path $ReloadFile) -and -not $Once) {
            # runs are synchronous, so no run of ours is active here; the lock check covers anything else
            if ((Get-LockState) -ne 'held') {
                Remove-Item $ReloadFile -Force
                Write-Status 'all' '偵測到 RELOAD 且沒有 run：重新載入最新的腳本與 projects.json。'
                Start-Reload
                $script:Reloading = $true
                break
            }
        }
        $ev = Wait-Event -Timeout 1
        if ($ev) {
            if ($ev.SourceIdentifier -like 'Handoff-*' -and -not $pendingAt) {
                $pendingAt = (Get-Date).AddSeconds($DebounceSec)
            }
            Clear-FsEvents
        }
        $now = Get-Date
        $due = ($pendingAt -and $now -ge $pendingAt) -or (($now - $lastCheck).TotalSeconds -ge $PollSec)
        if ($due) {
            $pendingAt = $null
            try { Invoke-Check } catch { Write-Status 'all' "錯誤：$($_.Exception.Message)" }
            Clear-FsEvents   # events raised during a run are covered by the re-check above
            $lastCheck = Get-Date
            if ($Once) { break }
        }
        if (($now - $lastBeat).TotalMinutes -ge $HeartbeatMin) {
            $lastBeat = $now
            $pausedNames = @($script:RcState.Keys)
            Write-Status 'all' ("心跳：監看中；就緒 {0} 份；{1}" -f $script:KnownReady.Count,
                $(if ($pausedNames.Count) { "Remote Control 暫停中：$($pausedNames -join ', ')" } else { '全部自動模式' }))
        }
    }
} finally {
    foreach ($w in $watchers) { $w.EnableRaisingEvents = $false }
    foreach ($sid in $sourceIds) { Unregister-Event -SourceIdentifier $sid -ErrorAction SilentlyContinue }
    foreach ($w in $watchers) { $w.Dispose() }
}
if ($script:Reloading) { [Environment]::Exit(0) }   # close the old window; the new process took over
