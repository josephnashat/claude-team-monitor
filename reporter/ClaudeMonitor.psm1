Set-StrictMode -Version Latest

$script:ReporterVersion = '1.4.1'
$script:MaxStr = 500

function Get-ReporterVersion { return $script:ReporterVersion }

function Get-ReporterHome {
    if ($env:CLAUDE_MONITOR_HOME) { return $env:CLAUDE_MONITOR_HOME }
    return (Join-Path $env:LOCALAPPDATA 'ClaudeMonitor')
}

function Get-StateDir {
    $d = Join-Path (Get-ReporterHome) 'state'
    if (-not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
    return $d
}

function Get-Prop {
    # Safe nested property read under strict mode; returns $null when any step is missing.
    param($Obj, [string[]]$Path)
    $cur = $Obj
    foreach ($p in $Path) {
        if ($null -eq $cur) { return $null }
        if ($cur -is [System.Collections.IDictionary]) {
            if (-not $cur.Contains($p)) { return $null }
            $cur = $cur[$p]
        } else {
            $prop = $cur.PSObject.Properties[$p]
            if ($null -eq $prop) { return $null }
            $cur = $prop.Value
        }
    }
    return $cur
}

function ConvertTo-Str {
    param($Value)
    if ($null -eq $Value) { return $null }
    $s = [string]$Value
    if ($s.Length -gt $script:MaxStr) { $s = $s.Substring(0, $script:MaxStr) }
    return $s
}

function Get-ClaudeAccount {
    param([string]$ConfigDir)
    try {
        $default = Join-Path $env:USERPROFILE '.claude'
        if ([string]::IsNullOrEmpty($ConfigDir)) { $ConfigDir = $default }
        $trimmed = $ConfigDir.TrimEnd('\', '/')
        if ($trimmed -ieq $default.TrimEnd('\', '/')) {
            $file = Join-Path $env:USERPROFILE '.claude.json'
        } else {
            $file = Join-Path $ConfigDir '.claude.json'
        }
        if (-not (Test-Path -LiteralPath $file)) { return $null }
        # JavaScriptSerializer, not ConvertFrom-Json: Windows PowerShell 5.1's ConvertFrom-Json fails
        # on .claude.json files whose project keys differ only in case (e.g. 'F:/x' and 'f:/x').
        Add-Type -AssemblyName System.Web.Extensions
        $js = New-Object Web.Script.Serialization.JavaScriptSerializer
        $js.MaxJsonLength = [int]::MaxValue
        $js.RecursionLimit = 1000
        $j = $js.DeserializeObject([IO.File]::ReadAllText($file, [Text.Encoding]::UTF8))
        if (-not ($j -is [Collections.IDictionary]) -or -not $j.ContainsKey('oauthAccount')) { return $null }
        $oa = $j['oauthAccount']
        if (-not ($oa -is [Collections.IDictionary])) { return $null }
        $email = if ($oa.ContainsKey('emailAddress')) { $oa['emailAddress'] } else { $null }
        $uuid = if ($oa.ContainsKey('accountUuid')) { $oa['accountUuid'] } else { $null }
        return @{ email = (ConvertTo-Str $email); uuid = (ConvertTo-Str $uuid) }
    } catch {
        return $null
    }
}

function Read-HeadBranch {
    param([string]$GitDir)
    $head = Join-Path $GitDir 'HEAD'
    if (-not (Test-Path -LiteralPath $head -PathType Leaf)) { return $null }
    $t = (Get-Content -LiteralPath $head -Raw).Trim()
    if ($t -match '^ref:\s*refs/heads/(.+)$') { return $Matches[1].Trim() }
    if ($t -match '^ref:\s*(.+)$') { return $Matches[1].Trim() }
    if ($t -match '^[0-9a-fA-F]{7,}$') { return $t.Substring(0, 7) }
    return $null
}

function Get-GitBranch {
    param([string]$Cwd)
    try {
        if ([string]::IsNullOrEmpty($Cwd)) { return $null }
        $dir = $Cwd
        while ($dir) {
            $g = Join-Path $dir '.git'
            if (Test-Path -LiteralPath $g -PathType Container) { return (Read-HeadBranch $g) }
            if (Test-Path -LiteralPath $g -PathType Leaf) {
                $t = (Get-Content -LiteralPath $g -Raw).Trim()
                if ($t -match '^gitdir:\s*(.+)$') {
                    $gd = $Matches[1].Trim()
                    if (-not [IO.Path]::IsPathRooted($gd)) { $gd = Join-Path $dir $gd }
                    return (Read-HeadBranch $gd)
                }
                return $null
            }
            $parent = Split-Path -Parent $dir
            if ([string]::IsNullOrEmpty($parent) -or $parent -eq $dir) { break }
            $dir = $parent
        }
        return $null
    } catch {
        return $null
    }
}

function Find-LocalIp {
    $ip = $null
    try {
        foreach ($nic in [System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
            if ($nic.OperationalStatus -ne 'Up') { continue }
            if ($nic.NetworkInterfaceType -eq 'Loopback' -or $nic.NetworkInterfaceType -eq 'Tunnel') { continue }
            $props = $nic.GetIPProperties()
            $gw = $props.GatewayAddresses | Where-Object { $_.Address.AddressFamily -eq 'InterNetwork' -and $_.Address.ToString() -ne '0.0.0.0' } | Select-Object -First 1
            if (-not $gw) { continue }
            $ua = $props.UnicastAddresses | Where-Object { $_.Address.AddressFamily -eq 'InterNetwork' } | Select-Object -First 1
            if ($ua) { $ip = $ua.Address.ToString(); break }
        }
    } catch { $ip = $null }
    if (-not $ip) {
        try {
            $a = [System.Net.Dns]::GetHostAddresses([System.Net.Dns]::GetHostName()) |
                Where-Object { $_.AddressFamily -eq 'InterNetwork' -and -not $_.ToString().StartsWith('169.254.') -and -not $_.ToString().StartsWith('127.') } |
                Select-Object -First 1
            if ($a) { $ip = $a.ToString() }
        } catch { $ip = $null }
    }
    return $ip
}

function ConvertTo-Num {
    # Returns [double] or $null when the value is missing or not numeric.
    param($Value)
    if ($null -eq $Value -or $Value -is [bool]) { return $null }
    $d = 0.0
    if ([double]::TryParse([string]$Value, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$d) -and -not [double]::IsNaN($d) -and -not [double]::IsInfinity($d)) { return $d }
    return $null
}

function Get-Leaf {
    param($Path)
    if ($null -eq $Path) { return $null }
    try {
        $t = ([string]$Path).TrimEnd([char]92, '/')
        if ([string]::IsNullOrEmpty($t)) { return $null }
        $leaf = [IO.Path]::GetFileName($t)
        if ([string]::IsNullOrEmpty($leaf)) { return $null }
        return $leaf
    } catch { return $null }
}

function Get-DeviceContext {
    $cache = $null
    try { $cache = Join-Path (Get-StateDir) 'device.json' } catch { }
    try {
        if ($cache -and (Test-Path -LiteralPath $cache)) {
            $age = (Get-Date) - (Get-Item -LiteralPath $cache).LastWriteTime
            if ($age.TotalMinutes -lt 10) {
                $j = Get-Content -LiteralPath $cache -Raw | ConvertFrom-Json
                return @{ computer = (Get-Prop $j @('computer')); user = (Get-Prop $j @('user')); local_ip = (Get-Prop $j @('local_ip')) }
            }
        }
    } catch { }
    $d = @{ computer = (ConvertTo-Str $env:COMPUTERNAME); user = (ConvertTo-Str $env:USERNAME); local_ip = (Find-LocalIp) }
    try { if ($cache) { $d | ConvertTo-Json -Compress | Set-Content -LiteralPath $cache -Encoding UTF8 } } catch { }
    return $d
}

function New-ReportPayload {
    param(
        [Parameter(Mandatory)][string]$Event,
        [psobject]$HookInput,
        $Account,
        $Device,
        [string]$Reason
    )
    # cwd is where Claude Code runs; the project is the project root (workspace.project_dir in the
    # status line, CLAUDE_PROJECT_DIR for hooks), so a cd into a subfolder does not change it.
    $cwd = Get-Prop $HookInput @('cwd')
    if (-not $cwd) { $cwd = Get-Prop $HookInput @('workspace', 'current_dir') }
    $projectDir = Get-Prop $HookInput @('workspace', 'project_dir')
    if (-not $projectDir) { $projectDir = $env:CLAUDE_PROJECT_DIR }
    if (-not $projectDir) { $projectDir = $cwd }
    if (-not $cwd) { $cwd = $projectDir }
    $project = Get-Leaf $projectDir

    $payload = @{ v = $script:ReporterVersion; event = $Event }
    if ($Reason) { $payload.reason = (ConvertTo-Str $Reason) }

    if ($Account) {
        $payload.account = @{ email = (ConvertTo-Str (Get-Prop $Account @('email'))); uuid = (ConvertTo-Str (Get-Prop $Account @('uuid'))) }
    } else {
        $payload.account = $null
    }

    $payload.session = @{
        id         = (ConvertTo-Str (Get-Prop $HookInput @('session_id')))
        title      = (ConvertTo-Str (Get-Prop $HookInput @('session_name')))
        cwd        = (ConvertTo-Str $cwd)
        project    = (ConvertTo-Str $project)
        branch     = (ConvertTo-Str (Get-GitBranch ([string]$cwd)))
        model      = (ConvertTo-Str (Get-Prop $HookInput @('model', 'id')))
        cc_version = (ConvertTo-Str (Get-Prop $HookInput @('version')))
    }

    $payload.device = @{
        computer = (ConvertTo-Str (Get-Prop $Device @('computer')))
        user     = (ConvertTo-Str (Get-Prop $Device @('user')))
        local_ip = (ConvertTo-Str (Get-Prop $Device @('local_ip')))
    }

    if ($Event -eq 'status') {
        $in = ConvertTo-Num (Get-Prop $HookInput @('context_window', 'total_input_tokens'))
        $out = ConvertTo-Num (Get-Prop $HookInput @('context_window', 'total_output_tokens'))
        $cost = ConvertTo-Num (Get-Prop $HookInput @('cost', 'total_cost_usd'))
        $u = @{}
        if ($null -ne $in -and [math]::Abs($in) -lt 9e18) { $u.input_tokens = [int64]$in }
        if ($null -ne $out -and [math]::Abs($out) -lt 9e18) { $u.output_tokens = [int64]$out }
        if ($null -ne $cost) { $u.cost_usd = $cost }
        if ($u.Count -gt 0) { $payload.usage = $u }
        $limits = @{}
        foreach ($w in 'five_hour', 'seven_day') {
            $pct = ConvertTo-Num (Get-Prop $HookInput @('rate_limits', $w, 'used_percentage'))
            if ($null -eq $pct) { continue }
            $win = @{ pct = [math]::Min(100.0, [math]::Max(0.0, [math]::Round($pct, 1))) }
            $rs = ConvertTo-Num (Get-Prop $HookInput @('rate_limits', $w, 'resets_at'))
            if ($null -ne $rs -and [math]::Abs($rs) -lt 9e12) { $win.resets_at = [int64]$rs }
            $limits[$w] = $win
        }
        if ($limits.Count -gt 0) { $payload.limits = $limits }
    }
    return $payload
}

function Get-SessionStateFile {
    param([Parameter(Mandatory)][string]$SessionId)
    $safe = ($SessionId -replace '[^A-Za-z0-9._-]', '_')
    return (Join-Path (Get-StateDir) ($safe + '.json'))
}

function Read-SessionState {
    # The state\<sid>.json content as a hashtable (empty when missing or unreadable).
    param([Parameter(Mandatory)][string]$File)
    $h = @{}
    try {
        if (Test-Path -LiteralPath $File) {
            $j = Get-Content -LiteralPath $File -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($j) { foreach ($p in $j.PSObject.Properties) { $h[$p.Name] = $p.Value } }
        }
    } catch { }
    return $h
}

function Save-SessionAccount {
    # Remembers the last account seen in a session (state\<sid>.json), so session_end can still
    # name it after /logout has cleared oauthAccount.
    param([Parameter(Mandatory)][string]$SessionId, [Parameter(Mandatory)]$Account)
    $email = ConvertTo-Str (Get-Prop $Account @('email'))
    if (-not $email) { return }
    $uuid = ConvertTo-Str (Get-Prop $Account @('uuid'))
    $file = Get-SessionStateFile $SessionId
    $st = Read-SessionState $file
    if ([string]$st['account_email'] -eq $email -and [string]$st['account_uuid'] -eq [string]$uuid) { return }
    $st['account_email'] = $email
    $st['account_uuid'] = $uuid
    try { $st | ConvertTo-Json -Compress | Set-Content -LiteralPath $file -Encoding UTF8 } catch { }
}

function Get-ProcessInfo {
    # Default process lookup: one Win32_Process row (Name, ParentProcessId, CreationDate) or $null.
    param([Parameter(Mandatory)][int]$ProcId)
    return Get-CimInstance -ClassName Win32_Process -Filter ("ProcessId=" + $ProcId) -ErrorAction Stop
}

function ConvertTo-ProcessStart {
    param($Created)
    if ($Created -isnot [datetime]) { return $null }
    return $Created.ToUniversalTime().ToString('o')
}

function Find-ClaudeProcess {
    # Walks up from the hook's PowerShell to the Claude Code process (claude.exe, or node.exe for
    # npm installs). Returns @{ pid; started } or $null. -GetProcess takes a pid (param $ProcId).
    param([int]$StartPid = $PID, [scriptblock]$GetProcess = { param($ProcId) Get-ProcessInfo -ProcId $ProcId })
    try {
        $cur = $StartPid
        for ($i = 0; $i -lt 6 -and $cur -gt 0; $i++) {
            $p = & $GetProcess $cur
            if (-not $p) { return $null }
            if ($p.Name -in 'claude.exe', 'node.exe') {
                $started = ConvertTo-ProcessStart $p.CreationDate
                if (-not $started) { return $null }
                return @{ pid = [int]$cur; started = $started }
            }
            $cur = [int]$p.ParentProcessId
        }
    } catch { }
    return $null
}

function Save-SessionProcess {
    param([Parameter(Mandatory)][string]$SessionId, [Parameter(Mandatory)][hashtable]$Process)
    $file = Get-SessionStateFile $SessionId
    $st = Read-SessionState $file
    $st['process_pid'] = [int]$Process.pid
    $st['process_started'] = [string]$Process.started
    try { $st | ConvertTo-Json -Compress | Set-Content -LiteralPath $file -Encoding UTF8 } catch { }
}

function Get-SessionProcess {
    param([Parameter(Mandatory)][string]$SessionId)
    $st = Read-SessionState (Get-SessionStateFile $SessionId)
    if (-not $st['process_pid'] -or -not $st['process_started']) { return $null }
    return @{ pid = [int]$st['process_pid']; started = [string]$st['process_started'] }
}

function Test-SavedProcess {
    # True when the recorded PID still names a process with the recorded start time
    # (a reused PID does not count).
    param([Parameter(Mandatory)]$Saved, [Parameter(Mandatory)][scriptblock]$GetProcess)
    try {
        $p = & $GetProcess $Saved.pid
        if (-not $p) { return $false }
        $now = ConvertTo-ProcessStart $p.CreationDate
        if (-not $now) { return $false }
        $a = [datetime]::Parse($now, $null, [Globalization.DateTimeStyles]::RoundtripKind)
        $b = [datetime]::Parse($Saved.started, $null, [Globalization.DateTimeStyles]::RoundtripKind)
        return ($a.ToUniversalTime().Ticks -eq $b.ToUniversalTime().Ticks)
    } catch { return $false }
}

function Test-SessionRunning {
    # True while the session's recorded Claude Code process is still running.
    param(
        [Parameter(Mandatory)][string]$SessionId,
        [scriptblock]$GetProcess = { param($ProcId) Get-ProcessInfo -ProcId $ProcId }
    )
    $saved = Get-SessionProcess -SessionId $SessionId
    if (-not $saved) { return $false }
    return (Test-SavedProcess -Saved $saved -GetProcess $GetProcess)
}

function Stop-SessionProcess {
    # Stops the session's Claude Code process, but only if the PID still belongs to the process that
    # was recorded (same creation time): a reused PID is never touched.
    # Returns 'stopped' | 'not_running' | 'still_running' (the stop failed or it outlived the wait).
    param(
        [Parameter(Mandatory)][string]$SessionId,
        [scriptblock]$GetProcess = { param($ProcId) Get-ProcessInfo -ProcId $ProcId },
        [scriptblock]$Stop = { param($ProcId) Stop-Process -Id $ProcId -Force -ErrorAction Stop },
        [int]$WaitSeconds = 10
    )
    $saved = Get-SessionProcess -SessionId $SessionId
    if (-not $saved) { return 'not_running' }
    $isSame = { Test-SavedProcess -Saved $saved -GetProcess $GetProcess }
    if (-not (& $isSame)) { return 'not_running' }
    try { & $Stop $saved.pid } catch { }
    $deadline = (Get-Date).AddSeconds($WaitSeconds)
    while ((Get-Date) -lt $deadline -and (& $isSame)) { Start-Sleep -Milliseconds 200 }
    if (& $isSame) { return 'still_running' }
    return 'stopped'
}

function Save-SessionNotice {
    # The account-switch notice for a session's status line, shown until Until (UTC) in every
    # window of that session except the new one running in Folder.
    param([Parameter(Mandatory)][string]$SessionId, [Parameter(Mandatory)][string]$Text, [Parameter(Mandatory)][datetime]$Until, [string]$Folder)
    $file = Get-SessionStateFile $SessionId
    $st = Read-SessionState $file
    $st['switch_notice'] = $Text
    $st['switch_notice_until'] = $Until.ToUniversalTime().ToString('o')
    $st['switch_notice_folder'] = $Folder
    [IO.File]::WriteAllText($file, ($st | ConvertTo-Json -Compress), (New-Object Text.UTF8Encoding $false))
}

function Save-SessionPrompt {
    # Marks the session as reopened for a prompt request (the stop hook sends the answer of the
    # first turn after OpenedAt) and drops the prompt notice: the old window is gone, and the new
    # one runs in the same folder, where the notice would otherwise show.
    param([Parameter(Mandatory)][string]$SessionId, [Parameter(Mandatory)][long]$RequestId, [Parameter(Mandatory)][datetime]$OpenedAt)
    $file = Get-SessionStateFile $SessionId
    $st = Read-SessionState $file
    $st['prompt_request_id'] = $RequestId
    $st['prompt_opened_at'] = $OpenedAt.ToUniversalTime().ToString('o')
    foreach ($k in 'switch_notice', 'switch_notice_until', 'switch_notice_folder') { $st.Remove($k) }
    [IO.File]::WriteAllText($file, ($st | ConvertTo-Json -Compress), (New-Object Text.UTF8Encoding $false))
}

function Get-SessionNotice {
    # The session's switch notice text while it is valid, else $null.
    param([Parameter(Mandatory)][string]$SessionId, [string]$ConfigDir, [datetime]$Now = (Get-Date))
    try {
        $st = Read-SessionState (Get-SessionStateFile $SessionId)
        $text = $st['switch_notice']
        if ($text -isnot [string] -or -not $text) { return $null }
        $until = [datetime]::Parse([string]$st['switch_notice_until'], $null, [Globalization.DateTimeStyles]::RoundtripKind)
        if ($until.ToUniversalTime() -le $Now.ToUniversalTime()) { return $null }
        $folder = Get-ConfigDirKey ([string]$st['switch_notice_folder'])
        if ($folder -and $folder -eq (Get-ConfigDirKey $ConfigDir)) { return $null }
        return $text
    } catch { return $null }
}

function Get-SessionAccount {
    param([Parameter(Mandatory)][string]$SessionId)
    $st = Read-SessionState (Get-SessionStateFile $SessionId)
    if (-not $st['account_email']) { return $null }
    return @{ email = [string]$st['account_email']; uuid = $(if ($st['account_uuid']) { [string]$st['account_uuid'] } else { $null }) }
}

function Get-ConfigDirKey {
    # Normalized key for a Claude config folder (full path, no trailing slash, lower case).
    param([string]$Dir)
    if ([string]::IsNullOrWhiteSpace($Dir)) { return $null }
    $d = $Dir
    try { $d = [IO.Path]::GetFullPath($Dir) } catch { }
    return $d.TrimEnd([char]92, '/').ToLowerInvariant()
}

function Get-ConfigDirEntries {
    # config.json folder entries as an ordered hashtable key -> pscustomobject
    # (config_dir, previous_statusline, previous_statusline_object). A legacy single-folder
    # config.json yields one entry for its config_dir.
    param($Config)
    $map = [ordered]@{}
    if ($null -eq $Config) { return $map }
    $dirs = Get-Prop $Config @('config_dirs')
    if ($null -ne $dirs) {
        $props = if ($dirs -is [System.Collections.IDictionary]) { $dirs.GetEnumerator() | ForEach-Object { [pscustomobject]@{ Name = $_.Key; Value = $_.Value } } } else { $dirs.PSObject.Properties }
        foreach ($p in $props) {
            $v = $p.Value
            $map[[string]$p.Name] = [pscustomobject]@{
                config_dir = (Get-Prop $v @('config_dir'))
                previous_statusline = (Get-Prop $v @('previous_statusline'))
                previous_statusline_object = (Get-Prop $v @('previous_statusline_object'))
            }
        }
        return $map
    }
    $dir = Get-Prop $Config @('config_dir')
    $key = Get-ConfigDirKey $dir
    if ($key) {
        $map[$key] = [pscustomobject]@{
            config_dir = $dir
            previous_statusline = (Get-Prop $Config @('previous_statusline'))
            previous_statusline_object = (Get-Prop $Config @('previous_statusline_object'))
        }
    }
    return $map
}

function Resolve-ClaudeConfigDir {
    # The Claude config folder this run belongs to: CLAUDE_CONFIG_DIR (Claude Code passes it to
    # hooks and the status line), else config.json config_dir, else the default. With several
    # folders installed and no env var, Claude Code is using the default folder.
    param($Config)
    if ($env:CLAUDE_CONFIG_DIR) { return $env:CLAUDE_CONFIG_DIR }
    $default = Join-Path $env:USERPROFILE '.claude'
    if ((Get-ConfigDirEntries $Config).Count -gt 1) { return $default }
    $dir = Get-Prop $Config @('config_dir')
    if ($dir) { return [string]$dir }
    return $default
}

function Get-PreviousStatusline {
    # The status line command that was in place before install, for the given config folder.
    param($Config, [string]$ConfigDir)
    $key = Get-ConfigDirKey $ConfigDir
    if (-not $key) { return $null }
    $map = Get-ConfigDirEntries $Config
    if (-not $map.Contains($key)) { return $null }
    $cmd = $map[$key].previous_statusline
    if ($cmd -is [string] -and $cmd) { return $cmd }
    return $null
}

function Test-ShouldSend {
    param(
        [Parameter(Mandatory)][string]$SessionId,
        [Parameter(Mandatory)][hashtable]$Payload,
        [datetime]$Now = (Get-Date)
    )
    $file = Get-SessionStateFile $SessionId

    $fh = Get-Prop $Payload @('limits', 'five_hour', 'pct')
    $sd = Get-Prop $Payload @('limits', 'seven_day', 'pct')
    $cur = @{
        sent  = $Now.ToString('o')
        event = [string](Get-Prop $Payload @('event'))
        model = [string](Get-Prop $Payload @('session', 'model'))
        title = [string](Get-Prop $Payload @('session', 'title'))
        project = [string](Get-Prop $Payload @('session', 'project'))
        five  = $(if ($null -ne $fh) { [int][math]::Floor([double]$fh) } else { $null })
        seven = $(if ($null -ne $sd) { [int][math]::Floor([double]$sd) } else { $null })
    }

    $send = $true
    if (Test-Path -LiteralPath $file) {
        try {
            $prev = Get-Content -LiteralPath $file -Raw -Encoding UTF8 | ConvertFrom-Json
            # Keep the remembered session account (see Save-SessionAccount).
            foreach ($k in 'account_email', 'account_uuid', 'process_pid', 'process_started', 'switch_notice', 'switch_notice_until', 'switch_notice_folder', 'prompt_request_id', 'prompt_opened_at') { $v = Get-Prop $prev @($k); if ($v) { $cur[$k] = $v } }
            $last = [datetime]::Parse((Get-Prop $prev @('sent')), $null, [Globalization.DateTimeStyles]::RoundtripKind)
            $send = (($Now - $last).TotalSeconds -ge 300)
            if (-not $send) {
                foreach ($k in 'event', 'model', 'title', 'project', 'five', 'seven') {
                    if ([string](Get-Prop $prev @($k)) -ne [string]$cur[$k]) { $send = $true; break }
                }
            }
        } catch { $send = $true }
    }
    if ($send) {
        try { $cur | ConvertTo-Json -Compress | Set-Content -LiteralPath $file -Encoding UTF8 } catch { }
    }
    return $send
}

function Write-ReporterLog {
    param([Parameter(Mandatory)][string]$Message)
    try {
        $home_ = Get-ReporterHome
        if (-not (Test-Path -LiteralPath $home_)) { New-Item -ItemType Directory -Path $home_ -Force | Out-Null }
        $log = Join-Path $home_ 'reporter.log'
        if ((Test-Path -LiteralPath $log) -and (Get-Item -LiteralPath $log).Length -gt 1MB) {
            $bytes = [IO.File]::ReadAllBytes($log)
            $keep = 512KB
            $tail = New-Object byte[] $keep
            [Array]::Copy($bytes, $bytes.Length - $keep, $tail, 0, $keep)
            [IO.File]::WriteAllBytes($log, $tail)
        }
        $line = '{0} {1}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $Message
        [IO.File]::AppendAllText($log, $line + [Environment]::NewLine)
    } catch { }
}

function Save-PollStamp {
    # Written by every run of the background check (Invoke-SwitchPoll), network or not.
    param([datetime]$Now = (Get-Date))
    try { [IO.File]::WriteAllText((Join-Path (Get-StateDir) 'last-poll.txt'), $Now.ToUniversalTime().ToString('o')) } catch { }
}

function Invoke-SwitchTaskRepair {
    # Self-repair, run by the detached sender after Claude Code activity: when the background check
    # (scheduled task "ClaudeMonitor switch") has not run for 10 minutes, start it again, or
    # re-register it when it is missing. Local only (a file read; Task Scheduler only when stale),
    # at most one attempt per 10 minutes. Does nothing before the check has ever run on this PC.
    # Returns 'ok', 'skipped', 'started', 'registered' or 'failed'. Never throws.
    param(
        [datetime]$Now = (Get-Date),
        [scriptblock]$Exists = { [bool](Get-ScheduledTask -TaskName 'ClaudeMonitor switch' -ErrorAction SilentlyContinue) },
        [scriptblock]$Start = { Start-ScheduledTask -TaskName 'ClaudeMonitor switch' },
        [scriptblock]$Register = {
            . (Join-Path (Get-ReporterHome) 'SettingsHelpers.ps1')
            Register-SwitchTask (Join-Path (Get-ReporterHome) 'switch-launch.vbs')
        }
    )
    try {
        $dir = Get-StateDir
        $poll = Join-Path $dir 'last-poll.txt'
        if (-not (Test-Path -LiteralPath $poll -PathType Leaf)) { return 'skipped' }
        $utc = $Now.ToUniversalTime()
        $last = [datetime]::Parse(([IO.File]::ReadAllText($poll)).Trim(), $null, [Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()
        if (($utc - $last).TotalMinutes -lt 10) { return 'ok' }
        $mark = Join-Path $dir 'last-repair.txt'
        if (Test-Path -LiteralPath $mark -PathType Leaf) {
            $tried = [datetime]::Parse(([IO.File]::ReadAllText($mark)).Trim(), $null, [Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()
            if (($utc - $tried).TotalMinutes -lt 10) { return 'skipped' }
        }
        [IO.File]::WriteAllText($mark, $utc.ToString('o'))
        # Tests (custom home or task log mode) never touch the real Task Scheduler unless they
        # pass their own -Start.
        if (($env:CLAUDE_MONITOR_SWITCH_TASK_LOG -or $env:CLAUDE_MONITOR_HOME) -and -not $PSBoundParameters.ContainsKey('Start')) { return 'skipped' }
        if (& $Exists) {
            & $Start
            Write-ReporterLog 'repair: background check had stopped, started it again'
            return 'started'
        }
        & $Register
        Write-ReporterLog 'repair: background check was missing, registered it again'
        return 'registered'
    } catch {
        Write-ReporterLog ('repair failed: ' + $_.Exception.GetType().Name)
        return 'failed'
    }
}

function Read-ReporterConfig {
    $f = Join-Path (Get-ReporterHome) 'config.json'
    if (-not (Test-Path -LiteralPath $f)) { return $null }
    return (Get-Content -LiteralPath $f -Raw -Encoding UTF8 | ConvertFrom-Json)
}

function Read-StdinJson {
    # Reads all of stdin as UTF-8 and parses it; returns an empty object when absent or invalid.
    $empty = [pscustomobject]@{}
    try {
        [Console]::InputEncoding = [Text.Encoding]::UTF8
        $raw = [Console]::In.ReadToEnd()
        if ([string]::IsNullOrWhiteSpace($raw)) { return $empty }
        $j = $raw | ConvertFrom-Json
        if ($null -eq $j) { return $empty }
        return $j
    } catch { return $empty }
}

function Add-ReportToOutbox {
    # Writes the payload to outbox\<guid>.json (UTF-8, no BOM) and starts the detached sender.
    param([Parameter(Mandatory)][hashtable]$Payload)
    $dir = Join-Path (Get-ReporterHome) 'outbox'
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $file = Join-Path $dir ([guid]::NewGuid().ToString('N') + '.json')
    $json = $Payload | ConvertTo-Json -Depth 6 -Compress
    [IO.File]::WriteAllText($file, $json, (New-Object Text.UTF8Encoding $false))
    if ($env:CLAUDE_MONITOR_NO_SPAWN) { return }   # test seam: skip the detached sender
    $send = Join-Path $PSScriptRoot 'send.ps1'
    Start-Process powershell -WindowStyle Hidden -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $send + '"'), ('"' + $file + '"')
}

function Invoke-RpcCall {
    # Synchronous POST to a device RPC with this PC's token; returns the server's result.
    param([Parameter(Mandatory)]$Config, [Parameter(Mandatory)][string]$Rpc, [Parameter(Mandatory)][hashtable]$Body, [int]$TimeoutSec = 5)
    $b = @{ p_token = $Config.device_token }
    foreach ($k in $Body.Keys) { $b[$k] = $Body[$k] }
    $json = $b | ConvertTo-Json -Depth 8 -Compress
    # Windows PowerShell 5.1 may default to TLS 1.0/1.1, which Supabase refuses.
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    $headers = @{ apikey = $Config.anon_key; Authorization = 'Bearer ' + $Config.anon_key }
    $uri = ([string]$Config.supabase_url).TrimEnd('/') + '/rest/v1/rpc/' + $Rpc
    return (Invoke-RestMethod -Uri $uri -Method Post -Headers $headers -TimeoutSec $TimeoutSec `
        -ContentType 'application/json; charset=utf-8' -Body ([Text.Encoding]::UTF8.GetBytes($json)))
}

function Invoke-ReportCall {
    # Synchronous POST of one payload to the report() RPC; returns the server's result.
    param([Parameter(Mandatory)]$Config, [Parameter(Mandatory)]$Payload)
    return (Invoke-RpcCall -Config $Config -Rpc 'report' -Body @{ p_payload = $Payload })
}

function Send-OutboxPayload {
    # Sends one queued outbox item. A prompt answer ({ rpc: 'prompt_answer', id, transcript_path,
    # since }) is extracted from the transcript here, in the detached sender, and goes to
    # prompt_answer(); without a readable since the answer is '' (the server shows
    # "(no text answer)"). Everything else goes to report(). -Call takes ($Config, $Rpc, $Body).
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)]$Payload,
        [scriptblock]$Call = { param($Config, $Rpc, $Body) Invoke-RpcCall -Config $Config -Rpc $Rpc -Body $Body }
    )
    if ([string](Get-Prop $Payload @('rpc')) -eq 'prompt_answer') {
        $id = Get-Prop $Payload @('id')
        $since = ConvertTo-UtcTime (Get-Prop $Payload @('since'))
        $answer = ''
        if ($null -ne $since) {
            $answer = Get-LastAssistantText -TranscriptPath ([string](Get-Prop $Payload @('transcript_path'))) -Since $since
        }
        return (& $Call $Config 'prompt_answer' @{
            p_id     = $(if ($null -ne $id) { [long]$id } else { $null })
            p_answer = [string]$answer
        })
    }
    return (& $Call $Config 'report' @{ p_payload = $Payload })
}

function ConvertTo-UtcTime {
    # A transcript / state timestamp ([datetime] or ISO 8601 text) as UTC; $null when unreadable.
    param($Value)
    if ($Value -is [datetime]) { return $Value.ToUniversalTime() }
    if ($Value -isnot [string] -or -not $Value) { return $null }
    $d = [datetime]::MinValue
    if ([datetime]::TryParse($Value, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]'AdjustToUniversal,AssumeUniversal', [ref]$d)) { return $d }
    return $null
}

function Find-LastAssistantMessage {
    # Walks transcript lines from the end. Returns @{ Text; Complete }: Text is the joined text
    # parts of the last main-thread assistant message after Since ('' when none); Complete is
    # true when an older line ended the search (an earlier message, or one at/before Since), so
    # the lines before the given ones cannot change the result.
    param([string[]]$Lines, [datetime]$Since)
    $parts = New-Object 'System.Collections.Generic.List[string]'
    $msgId = $null
    $found = $false
    for ($i = $Lines.Length - 1; $i -ge 0; $i--) {
        $l = $Lines[$i]
        if ($l.IndexOf('"assistant"') -lt 0) { continue }
        $j = $null
        try { $j = $l | ConvertFrom-Json } catch { continue }
        if ([string](Get-Prop $j @('type')) -ne 'assistant') { continue }
        if ((Get-Prop $j @('isSidechain')) -eq $true) { continue }
        $ts = ConvertTo-UtcTime (Get-Prop $j @('timestamp'))
        if ($null -eq $ts -or $ts -le $Since) { return @{ Text = ($parts -join "`n`n"); Complete = $true } }
        $id = [string](Get-Prop $j @('message', 'id'))
        if ($found -and (-not $id -or $id -ne $msgId)) { return @{ Text = ($parts -join "`n`n"); Complete = $true } }
        $found = $true
        $msgId = $id
        $content = Get-Prop $j @('message', 'content')
        $texts = @()
        if ($content -is [string]) { if ($content) { $texts = @($content) } }
        else {
            foreach ($c in @($content)) {
                if ([string](Get-Prop $c @('type')) -eq 'text') {
                    $t = Get-Prop $c @('text')
                    if ($t -is [string] -and $t) { $texts += $t }
                }
            }
        }
        # Walking backwards: put this line's parts before the ones already collected.
        $parts.InsertRange(0, [string[]]$texts)
    }
    return @{ Text = ($parts -join "`n`n"); Complete = $false }
}

function Get-LastAssistantText {
    # Claude's final text of the turn: the text parts of the last main-thread assistant message
    # written after Since, joined by a blank line; '' when there is none (e.g. tool use only).
    # Claude Code writes one JSONL line per content block; the blocks of one message share
    # message.id. Only the tail of the file is read (WindowBytes, doubled while the search has
    # not reached a line that ends it, up to the whole file), so a long history costs little.
    param([string]$TranscriptPath, [Parameter(Mandatory)][datetime]$Since, [long]$WindowBytes = 1MB)
    try {
        if (-not $TranscriptPath -or -not (Test-Path -LiteralPath $TranscriptPath -PathType Leaf)) { return '' }
        $since = $Since.ToUniversalTime()
        $utf8 = New-Object Text.UTF8Encoding $false
        # Claude Code may still hold the file open for writing.
        $fs = New-Object IO.FileStream($TranscriptPath, [IO.FileMode]::Open, [IO.FileAccess]::Read, ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
        try {
            $len = $fs.Length
            $window = [math]::Max([long]1, $WindowBytes)
            while ($true) {
                $offset = [math]::Max([long]0, $len - $window)
                $count = [int]($len - $offset)
                $buf = New-Object byte[] $count
                [void]$fs.Seek($offset, [IO.SeekOrigin]::Begin)
                $read = 0
                while ($read -lt $count) {
                    $n = $fs.Read($buf, $read, $count - $read)
                    if ($n -le 0) { break }
                    $read += $n
                }
                $lines = @($utf8.GetString($buf, 0, $read) -split "`r?`n")
                # Mid-file, the first line is (possibly) cut: drop it.
                if ($offset -gt 0) { $lines = if ($lines.Length -gt 1) { [string[]]$lines[1..($lines.Length - 1)] } else { [string[]]@() } }
                $r = Find-LastAssistantMessage -Lines $lines -Since $since
                if ($r.Complete -or $offset -eq 0) { return $r.Text }
                $window *= 2
            }
        } finally { $fs.Dispose() }
    } catch { return '' }
}

function Add-PromptAnswerToOutbox {
    # On the first Stop after a prompt reopened the session (Save-SessionPrompt), queues the
    # request for prompt_answer() and clears the marker, so later turns send nothing. The
    # transcript is not read here (the hook must stay instant): the detached sender extracts the
    # answer (Send-OutboxPayload). since is $null when the opening time is unreadable.
    param([Parameter(Mandatory)][string]$SessionId, [string]$TranscriptPath)
    $file = Get-SessionStateFile $SessionId
    $st = Read-SessionState $file
    $id = $st['prompt_request_id']
    if (-not $id) { return }
    try {
        $since = ConvertTo-UtcTime $st['prompt_opened_at']
        Add-ReportToOutbox -Payload @{
            rpc             = 'prompt_answer'
            id              = [long]$id
            transcript_path = $TranscriptPath
            since           = $(if ($null -ne $since) { $since.ToString('o') } else { $null })
        }
    } finally {
        $st = Read-SessionState $file
        $st.Remove('prompt_request_id')
        $st.Remove('prompt_opened_at')
        try { [IO.File]::WriteAllText($file, ($st | ConvertTo-Json -Compress), (New-Object Text.UTF8Encoding $false)) } catch { }
    }
}


# ---- /notify-<pc> commands, kept in sync with next_switch's "targets" by the background check ----
$script:NotifyMarker = '<!-- generated by ClaudeMonitor -->'
# SHA-256 of the static notify-joe.md shipped before 1.4.0 (LF line endings, reporter home put back
# as {{REPORTER_HOME}}): an unmarked notify-joe.md equal to one of them is ours to replace.
$script:LegacyNotifyHashes = @(
    '0101eb69fcbf8bbb952b330ed728af7adbc19c17315cde38d683ad7ad2b01030',
    'd0b5cca1217f17dcfe33a72ed69e16aa92560ada95d9af1072cef40c94396301',
    'edc4461495fbc74c2267f2872d654f8649ab2fec1b3b4b0a9b522331ca6a2e04')

function Get-NotifyTemplatePath {
    return (Join-Path (Get-ReporterHome) 'commands\notify-pc.template.md')
}

function ConvertTo-NotifyTargets {
    # The valid targets (id = a uuid, cmd = lowercase letters/digits joined by single dashes, name =
    # a string) as [{id, name, cmd}]; anything else is dropped. Duplicate commands keep the first.
    param([object[]]$Targets)
    $out = @()
    $seen = @{}
    foreach ($t in @($Targets)) {
        if ($null -eq $t) { continue }
        $id = Get-Prop $t @('id'); $name = Get-Prop $t @('name'); $cmd = Get-Prop $t @('cmd')
        if ($id -isnot [string] -or $id -cnotmatch '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$') { continue }
        if ($cmd -isnot [string] -or $cmd.Length -gt 60 -or $cmd -cnotmatch '^[a-z0-9]+(-[a-z0-9]+)*$') { continue }
        if ($name -isnot [string] -or [string]::IsNullOrWhiteSpace($name)) { continue }
        if ($seen.ContainsKey($cmd)) { continue }
        $seen[$cmd] = $true
        $out += [pscustomobject]@{ id = $id.ToLowerInvariant(); name = $name; cmd = $cmd }
    }
    return $out
}

function New-NotifyCommandText {
    # The notify-<cmd>.md text for one target, from the template (LF line endings).
    param([Parameter(Mandatory)][string]$Template, [Parameter(Mandatory)]$Target, [Parameter(Mandatory)][string]$HomeFwd)
    # Control characters (a line break in a PC name) become spaces; the YAML value is double-quoted.
    $name = ([regex]::Replace([string]$Target.name, '[\p{C}]', ' ')).Trim()
    $yaml = $name.Replace('\', '\\').Replace('"', '\"')
    $t = $Template.Replace("`r`n", "`n")
    $t = $t.Replace('{{PC_NAME_YAML}}', $yaml).Replace('{{PC_NAME}}', $name).Replace('{{CMD}}', [string]$Target.cmd)
    return $t.Replace('{{PC_ID}}', [string]$Target.id).Replace('{{REPORTER_HOME}}', $HomeFwd)
}

function Test-OwnNotifyCommand {
    # True for a command file the reporter wrote: it carries the marker line, or it is an unchanged
    # copy of the static notify-joe.md shipped before 1.4.0.
    param([AllowEmptyString()][string]$Text, [Parameter(Mandatory)][string]$HomeFwd)
    if ($null -eq $Text) { return $false }
    $lf = $Text.Replace("`r`n", "`n")
    if ($lf -match ('(?m)^' + [regex]::Escape($script:NotifyMarker) + '$')) { return $true }
    $norm = $lf.Replace($HomeFwd, '{{REPORTER_HOME}}')
    $sha = [Security.Cryptography.SHA256]::Create()
    try { $hash = -join ($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($norm)) | ForEach-Object { $_.ToString('x2') }) } finally { $sha.Dispose() }
    return ($script:LegacyNotifyHashes -contains $hash)
}

function Read-CommandFile {
    param([string]$Path)
    try { return [IO.File]::ReadAllText($Path, [Text.Encoding]::UTF8) } catch { return $null }
}

function Sync-NotifyCommandFolder {
    # Makes <ConfigDir>\commands hold exactly one notify-<cmd>.md per target: writes missing files,
    # rewrites one only when its text differs, and deletes our own notify-*.md files that no target
    # needs. A file the user wrote (no marker) is never changed or deleted. Returns the changes.
    param([Parameter(Mandatory)][string]$ConfigDir, [object[]]$Targets = @(), [Parameter(Mandatory)][string]$Template, [Parameter(Mandatory)][string]$HomeFwd)
    $changes = 0
    if (-not (Test-Path -LiteralPath $ConfigDir -PathType Container)) { return 0 }
    $dir = Join-Path $ConfigDir 'commands'
    $want = @{}
    foreach ($t in @(ConvertTo-NotifyTargets $Targets)) {
        $want['notify-' + $t.cmd + '.md'] = New-NotifyCommandText -Template $Template -Target $t -HomeFwd $HomeFwd
    }
    $existing = @()
    if (Test-Path -LiteralPath $dir -PathType Container) {
        $existing = @(Get-ChildItem -LiteralPath $dir -File -Filter 'notify-*.md' -Force -ErrorAction SilentlyContinue | Where-Object { $_.Name -like 'notify-*.md' })
    }
    $utf8 = New-Object Text.UTF8Encoding $false
    $done = @{}
    foreach ($f in $existing) {
        $key = $f.Name.ToLowerInvariant()
        $text = Read-CommandFile $f.FullName
        if ($want.ContainsKey($key)) {
            $done[$key] = $true
            if ($text -ceq $want[$key]) { continue }
            if (-not (Test-OwnNotifyCommand -Text $text -HomeFwd $HomeFwd)) { continue }
            [IO.File]::WriteAllText($f.FullName, $want[$key], $utf8); $changes++
        } elseif (Test-OwnNotifyCommand -Text $text -HomeFwd $HomeFwd) {
            Remove-Item -LiteralPath $f.FullName -Force -ErrorAction Stop; $changes++
        }
    }
    foreach ($name in $want.Keys) {
        if ($done.ContainsKey($name)) { continue }
        if (-not (Test-Path -LiteralPath $dir -PathType Container)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        [IO.File]::WriteAllText((Join-Path $dir $name), $want[$name], $utf8); $changes++
    }
    return $changes
}

function Sync-NotifyCommands {
    # Called by the background check when next_switch returns "targets": syncs the /notify-<pc>
    # commands in every Claude config folder the reporter is installed in. Cheap when nothing
    # changed (a folder listing and a few small reads, no writes). Never throws; logs only counts.
    param([object[]]$Targets = @(), [string[]]$Folders, [string]$Template)
    try {
        if (-not $PSBoundParameters.ContainsKey('Template')) {
            $path = Get-NotifyTemplatePath
            if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return }
            $Template = [IO.File]::ReadAllText($path, [Text.Encoding]::UTF8)
        }
        if ([string]::IsNullOrEmpty($Template)) { return }
        if (-not $PSBoundParameters.ContainsKey('Folders')) {
            $Folders = @((Get-ConfigDirEntries (Read-ReporterConfig)).Values | ForEach-Object { $_.config_dir } | Where-Object { $_ -is [string] -and $_ })
        }
        $homeFwd = (Get-ReporterHome).Replace('\', '/')
        $changes = 0
        $seen = @{}
        foreach ($d in @($Folders)) {
            $k = Get-ConfigDirKey $d
            if (-not $k -or $seen.ContainsKey($k)) { continue }
            $seen[$k] = $true
            try { $changes += Sync-NotifyCommandFolder -ConfigDir $d -Targets $Targets -Template $Template -HomeFwd $homeFwd }
            catch { Write-ReporterLog ('notify commands: ' + $_.Exception.GetType().Name) }
        }
        if ($changes -gt 0) { Write-ReporterLog ('notify commands: {0} file(s) updated' -f $changes) }
    } catch {
        try { Write-ReporterLog ('notify commands: ' + $_.Exception.GetType().Name) } catch { }
    }
}

function Remove-NotifyCommands {
    # Uninstall: deletes our own notify-*.md files from <ConfigDir>\commands (never a user's file).
    # Returns the deleted paths.
    param([Parameter(Mandatory)][string]$ConfigDir, [Parameter(Mandatory)][string]$HomeFwd)
    $dir = Join-Path $ConfigDir 'commands'
    $removed = @()
    if (-not (Test-Path -LiteralPath $dir -PathType Container)) { return $removed }
    foreach ($f in @(Get-ChildItem -LiteralPath $dir -File -Filter 'notify-*.md' -Force -ErrorAction SilentlyContinue | Where-Object { $_.Name -like 'notify-*.md' })) {
        if (Test-OwnNotifyCommand -Text (Read-CommandFile $f.FullName) -HomeFwd $HomeFwd) {
            Remove-Item -LiteralPath $f.FullName -Force
            $removed += $f.FullName
        }
    }
    return $removed
}

Export-ModuleMember -Function Get-NotifyTemplatePath, ConvertTo-NotifyTargets, New-NotifyCommandText, Test-OwnNotifyCommand, Sync-NotifyCommandFolder, Sync-NotifyCommands, Remove-NotifyCommands, Save-PollStamp, Invoke-SwitchTaskRepair, Save-SessionNotice, Save-SessionPrompt, Get-SessionNotice, Find-ClaudeProcess, Save-SessionProcess, Get-SessionProcess, Stop-SessionProcess, Test-SessionRunning, Save-SessionAccount, Get-SessionAccount, Get-ConfigDirKey, Get-ConfigDirEntries, Resolve-ClaudeConfigDir, Get-PreviousStatusline, Get-Prop, Get-ProcessInfo, ConvertTo-ProcessStart, Invoke-ReportCall, Invoke-RpcCall, Send-OutboxPayload, Get-LastAssistantText, Add-PromptAnswerToOutbox, Get-ClaudeAccount, Get-GitBranch, Get-DeviceContext, New-ReportPayload, Test-ShouldSend, Write-ReporterLog, Get-ReporterVersion, Get-ReporterHome, Read-ReporterConfig, Read-StdinJson, Add-ReportToOutbox
