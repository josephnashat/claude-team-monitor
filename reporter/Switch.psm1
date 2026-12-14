Set-StrictMode -Version Latest
# Account folders for session switching: each account a PC uses gets its own Claude config folder
# under %USERPROFILE%\.claude-accounts. Claude Code keeps that account's login there; this module
# never reads .credentials.json and learns login state only from `claude auth status --text`.

Import-Module (Join-Path $PSScriptRoot 'ClaudeMonitor.psm1')
Import-Module (Join-Path $PSScriptRoot 'Update.psm1')
Import-Module (Join-Path $PSScriptRoot 'Messages.psm1')

$script:SyncItems = @('settings.json', 'CLAUDE.md', 'commands', 'agents', 'skills')

function Get-AccountsRoot {
    return (Join-Path $env:USERPROFILE '.claude-accounts')
}

function Get-DefaultConfigDir {
    return (Join-Path $env:USERPROFILE '.claude')
}

function Test-DefaultConfigDir {
    param([string]$Dir)
    return ((Get-ConfigDirKey $Dir) -eq (Get-ConfigDirKey (Get-DefaultConfigDir)))
}

function Test-AccountFolder {
    # True for a folder under %USERPROFILE%\.claude-accounts (the switch runner's own folders).
    # Any other folder is the developer's normal folder: a switch never changes it.
    param([string]$Dir)
    $key = Get-ConfigDirKey $Dir
    if (-not $key) { return $false }
    $root = (Get-ConfigDirKey (Get-AccountsRoot)) + '\'
    return $key.StartsWith($root, [StringComparison]::OrdinalIgnoreCase)
}

function Get-NormalFolders {
    # The developer's normal Claude config folders: installed config_dirs entries that are not
    # account folders, else the default folder. A malformed config.json gives the default folder.
    param($Config)
    if (-not $PSBoundParameters.ContainsKey('Config')) { try { $Config = Read-ReporterConfig } catch { $Config = $null } }
    $normals = @()
    try { $normals = @((Get-ConfigDirEntries $Config).Values | ForEach-Object { $_.config_dir } | Where-Object { $_ -is [string] -and $_ -and -not (Test-AccountFolder $_) }) } catch { }
    if ($normals.Count -eq 0) { $normals = @(Get-DefaultConfigDir) }
    return [string[]]$normals
}

function Get-NormalFolder {
    # The normal folder to copy settings and trust from: with several, the one the transcript came
    # from (Prefer) if it is one of them, else the default folder, else the first.
    param([string]$Prefer, $Config)
    $normals = if ($PSBoundParameters.ContainsKey('Config')) { @(Get-NormalFolders -Config $Config) } else { @(Get-NormalFolders) }
    if ($Prefer) {
        $pk = Get-ConfigDirKey $Prefer
        foreach ($n in $normals) { if ((Get-ConfigDirKey $n) -eq $pk) { return [string]$n } }
    }
    foreach ($n in $normals) { if (Test-DefaultConfigDir $n) { return [string]$n } }
    return [string]$normals[0]
}

function ConvertTo-SafeLabel {
    param([string]$Label)
    $s = ([string]$Label) -replace '[^A-Za-z0-9._-]', '_'
    $s = $s.Trim('.')
    if ($s.Length -gt 40) { $s = $s.Substring(0, 40).Trim('.') }
    if (-not $s) { return 'account' }
    return $s
}

function Invoke-ClaudeAuthStatus {
    # Runs `claude auth status --text` with CLAUDE_CONFIG_DIR set for the child process only.
    # The default folder runs without the variable: Claude Code keeps its state in
    # %USERPROFILE%\.claude.json only when CLAUDE_CONFIG_DIR is unset.
    param([string]$ConfigDir)
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = Join-Path $env:SystemRoot 'System32\cmd.exe'
    $psi.Arguments = '/d /c claude auth status --text'
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
    $psi.EnvironmentVariables.Remove('CLAUDE_CONFIG_DIR')
    if (-not (Test-DefaultConfigDir $ConfigDir)) { $psi.EnvironmentVariables['CLAUDE_CONFIG_DIR'] = $ConfigDir }
    $p = [Diagnostics.Process]::Start($psi)
    $errTask = $p.StandardError.ReadToEndAsync()
    $outTask = $p.StandardOutput.ReadToEndAsync()
    if (-not $p.WaitForExit(30000)) {
        # cmd.exe has started claude (and node) under it: end the whole tree.
        try { & (Join-Path $env:SystemRoot 'System32\taskkill.exe') /T /F /PID $p.Id 2>&1 | Out-Null } catch { }
        try { if (-not $p.HasExited) { $p.Kill() } } catch { }
        return @{ ExitCode = -1; Output = '' }
    }
    $null = $errTask.Result
    return @{ ExitCode = $p.ExitCode; Output = $outTask.Result }
}

function Get-LoginStatus {
    param(
        [Parameter(Mandatory)][string]$ConfigDir,
        [scriptblock]$Run = { param($ConfigDir) Invoke-ClaudeAuthStatus -ConfigDir $ConfigDir }
    )
    # known = the check gave a real answer: exit 1 (signed out) or exit 0 with an Email line.
    # A throw, a timeout, a missing `claude` (9009) or other output leaves the folder's owner unknown.
    $status = @{ email = $null; signed_in = $false; ends_at = $null; known = $false }
    try { $r = & $Run $ConfigDir } catch { return $status }
    if ($null -eq $r) { return $status }
    $text = (@($r.Output) | ForEach-Object { [string]$_ }) -join "`n"
    foreach ($line in ($text -split "`r?`n")) {
        if ($line -match '^\s*Email:\s*(\S+)') { $status.email = $Matches[1] }
        elseif ($line -match '^\s*Sign-in ends:.*\(([^)]+)\)') { $status.ends_at = $Matches[1].Trim() }
    }
    $status.known = (($r.ExitCode -eq 1) -or ($r.ExitCode -eq 0 -and $status.email))
    $status.signed_in = ($status.known -and $r.ExitCode -eq 0)
    return $status
}

function Get-KnownFolders {
    # The developer's normal folders (installed, else the default) plus every account folder.
    # A malformed config.json falls back to the default folder.
    param($Config)
    $list = New-Object Collections.Generic.List[string]
    $seen = @{}
    $installed = if ($PSBoundParameters.ContainsKey('Config')) { @(Get-NormalFolders -Config $Config) } else { @(Get-NormalFolders) }
    $accounts = @()
    $root = Get-AccountsRoot
    if (Test-Path -LiteralPath $root -PathType Container) {
        $accounts = @(Get-ChildItem -LiteralPath $root -Directory | ForEach-Object { $_.FullName })
    }
    foreach ($d in @($installed) + @($accounts)) {
        $k = Get-ConfigDirKey ([string]$d)
        if (-not $k -or $seen.ContainsKey($k)) { continue }
        if (-not (Test-Path -LiteralPath $d -PathType Container)) { continue }
        $seen[$k] = $true
        $list.Add([string]$d)
    }
    return $list.ToArray()
}

function Get-LoginReport {
    # [{email, signed_in, ends_at}] for every known folder that has a login email; one row per
    # email (case-insensitive), a signed-in folder wins over a signed-out one.
    param([scriptblock]$Run)
    $byEmail = [ordered]@{}
    foreach ($f in (Get-KnownFolders)) {
        $s = if ($Run) { Get-LoginStatus -ConfigDir $f -Run $Run } else { Get-LoginStatus -ConfigDir $f }
        if (-not $s.known -or -not $s.email) { continue }
        $k = $s.email.ToLowerInvariant()
        if (-not $byEmail.Contains($k) -or ($s.signed_in -and -not $byEmail[$k].signed_in)) { $byEmail[$k] = $s }
    }
    return @($byEmail.Values)
}

function Resolve-TargetFolder {
    # The folder to run the target account in. A folder already signed in to that email wins;
    # otherwise the label's folder, unless it belongs to another email (then <label>-2, -3, ...).
    param(
        [Parameter(Mandatory)][string]$Email,
        [Parameter(Mandatory)][string]$Label,
        [scriptblock]$Run
    )
    $status = { param($Dir) if ($Run) { Get-LoginStatus -ConfigDir $Dir -Run $Run } else { Get-LoginStatus -ConfigDir $Dir } }
    foreach ($f in (Get-KnownFolders)) {
        $s = & $status $f
        if ($s.signed_in -and $s.email -and ($s.email -ieq $Email)) { return @{ folder = $f; signed_in = $true } }
    }
    $root = Get-AccountsRoot
    $safe = ConvertTo-SafeLabel $Label
    for ($i = 1; $i -le 100; $i++) {
        $name = if ($i -eq 1) { $safe } else { "$safe-$i" }
        $dir = Join-Path $root $name
        if (Test-Path -LiteralPath $dir -PathType Leaf) { continue }
        if (-not (Test-Path -LiteralPath $dir)) {
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
            return @{ folder = $dir; signed_in = $false }
        }
        $s = & $status $dir
        # A folder whose login check failed may belong to another account: treat it as taken.
        if ($s.known -and (-not $s.email -or ($s.email -ieq $Email))) { return @{ folder = $dir; signed_in = [bool]$s.signed_in } }
    }
    throw "No free account folder for $safe"
}

function Find-Transcript {
    # Newest <folder>\projects\*\<sid>.jsonl; cwd is the last `cwd` field in the transcript.
    param(
        [Parameter(Mandatory)][string]$SessionId,
        [string[]]$Folders = (Get-KnownFolders)
    )
    if ($SessionId -cnotmatch '^[0-9a-fA-F-]{36}\z') { return $null }
    $best = $null
    foreach ($f in $Folders) {
        $projects = Join-Path $f 'projects'
        if (-not (Test-Path -LiteralPath $projects -PathType Container)) { continue }
        foreach ($pd in (Get-ChildItem -LiteralPath $projects -Directory)) {
            $file = Join-Path $pd.FullName "$SessionId.jsonl"
            if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { continue }
            $item = Get-Item -LiteralPath $file
            if ($null -eq $best -or $item.LastWriteTimeUtc -gt $best.item.LastWriteTimeUtc) { $best = @{ item = $item; dir = $pd.Name } }
        }
    }
    if ($null -eq $best) { return $null }
    $cwd = $null
    $lines = [IO.File]::ReadAllLines($best.item.FullName, [Text.Encoding]::UTF8)
    for ($i = $lines.Length - 1; $i -ge 0; $i--) {
        if ($lines[$i] -notmatch '"cwd"') { continue }
        try { $v = Get-Prop ($lines[$i] | ConvertFrom-Json) @('cwd') } catch { continue }
        if ($v -is [string] -and $v) { $cwd = $v; break }
    }
    return @{ path = $best.item.FullName; project_dir_name = $best.dir; cwd = $cwd }
}

function Get-ClaudeJsonPath {
    # Claude Code's state file for a config folder (the default folder keeps it in %USERPROFILE%).
    param([string]$ConfigDir)
    if (Test-DefaultConfigDir $ConfigDir) { return (Join-Path $env:USERPROFILE '.claude.json') }
    return (Join-Path $ConfigDir '.claude.json')
}

function New-JsonSerializer {
    # Case-sensitive dictionaries: .claude.json can hold project keys differing only in case,
    # which ConvertFrom-Json in Windows PowerShell 5.1 rejects.
    Add-Type -AssemblyName System.Web.Extensions
    $js = New-Object Web.Script.Serialization.JavaScriptSerializer
    $js.MaxJsonLength = [int]::MaxValue
    $js.RecursionLimit = 1000
    return $js
}

function Copy-FolderTrust {
    param([string]$Source, [string]$Target, [string]$Cwd)
    $key = $Cwd.Replace('\', '/').TrimEnd('/')
    $src = Get-ClaudeJsonPath $Source
    if (-not (Test-Path -LiteralPath $src -PathType Leaf)) { return }
    $js = New-JsonSerializer
    try { $sj = $js.DeserializeObject([IO.File]::ReadAllText($src, [Text.Encoding]::UTF8)) } catch { return }
    $trusted = $false
    $sp = if ($sj -is [Collections.IDictionary] -and $sj.ContainsKey('projects')) { $sj['projects'] } else { $null }
    if ($sp -is [Collections.IDictionary]) {
        foreach ($k in $sp.Keys) {
            if ($k.Replace('\', '/').TrimEnd('/') -ine $key) { continue }
            $e = $sp[$k]
            if ($e -is [Collections.IDictionary] -and $e.ContainsKey('hasTrustDialogAccepted') -and $e['hasTrustDialogAccepted'] -eq $true) { $trusted = $true; break }
        }
    }
    if (-not $trusted) { return }

    $dst = Get-ClaudeJsonPath $Target
    $tj = [Collections.Generic.Dictionary[string,object]]::new()
    if (Test-Path -LiteralPath $dst -PathType Leaf) {
        # An unreadable target file is left alone rather than replaced (it holds the login state).
        try { $tj = $js.DeserializeObject([IO.File]::ReadAllText($dst, [Text.Encoding]::UTF8)) } catch { return }
        if ($tj -isnot [Collections.IDictionary]) { return }
    }
    if (-not $tj.ContainsKey('projects') -or $tj['projects'] -isnot [Collections.IDictionary]) {
        $tj['projects'] = [Collections.Generic.Dictionary[string,object]]::new()
    }
    $tp = $tj['projects']
    $useKey = $key
    foreach ($k in @($tp.Keys)) { if ($k.Replace('\', '/').TrimEnd('/') -ieq $key) { $useKey = $k; break } }
    if (-not $tp.ContainsKey($useKey) -or $tp[$useKey] -isnot [Collections.IDictionary]) {
        $tp[$useKey] = [Collections.Generic.Dictionary[string,object]]::new()
    }
    if ($tp[$useKey].ContainsKey('hasTrustDialogAccepted') -and $tp[$useKey]['hasTrustDialogAccepted'] -eq $true) { return }
    $tp[$useKey]['hasTrustDialogAccepted'] = $true
    $tmp = $dst + '.claude-monitor.tmp'
    [IO.File]::WriteAllText($tmp, $js.Serialize($tj), (New-Object Text.UTF8Encoding $false))
    Move-Item -LiteralPath $tmp -Destination $dst -Force
}

function Register-AccountFolder {
    # Adds Target to the reporter's config_dirs with Source's previous status line, so hooks and
    # the status line report from it as from an installed folder.
    param([string]$Source, [string]$Target)
    $cfgFile = Join-Path (Get-ReporterHome) 'config.json'
    $cfg = Read-ReporterConfig
    if ($cfg -isnot [pscustomobject]) { return }
    $dirs = Get-ConfigDirEntries $cfg
    $srcKey = Get-ConfigDirKey $Source
    $from = if ($dirs.Contains($srcKey)) { $dirs[$srcKey] } else { $null }
    $dirs[(Get-ConfigDirKey $Target)] = [pscustomobject]@{
        config_dir = $Target
        previous_statusline = (Get-Prop $from @('previous_statusline'))
        previous_statusline_object = (Get-Prop $from @('previous_statusline_object'))
    }
    $cfg | Add-Member -NotePropertyName 'config_dirs' -NotePropertyValue $dirs -Force
    # WriteAllText keeps the file's restricted ACL (set by install.ps1).
    [IO.File]::WriteAllText($cfgFile, ($cfg | ConvertTo-Json -Depth 10), (New-Object Text.UTF8Encoding $false))
}

function Sync-AccountFolder {
    # Refreshes Target from the developer's folder (Source): settings, CLAUDE.md, commands,
    # agents, skills; folder trust for Cwd only if Source trusts it; registers Target.
    # Only account folders are ever written: the developer's normal folder is left as it is.
    param(
        [Parameter(Mandatory)][string]$Source,
        [Parameter(Mandatory)][string]$Target,
        [Parameter(Mandatory)][string]$Cwd
    )
    if (-not (Test-AccountFolder $Target)) { return }
    if ((Get-ConfigDirKey $Source) -eq (Get-ConfigDirKey $Target)) { return }
    New-Item -ItemType Directory -Path $Target -Force | Out-Null
    foreach ($name in $script:SyncItems) {
        $from = Join-Path $Source $name
        $to = Join-Path $Target $name
        if (Test-Path -LiteralPath $from -PathType Leaf) {
            Copy-Item -LiteralPath $from -Destination $to -Force
        } elseif (Test-Path -LiteralPath $from -PathType Container) {
            $base = (Get-Item -LiteralPath $from).FullName.TrimEnd('\')
            foreach ($file in (Get-ChildItem -LiteralPath $from -Recurse -File -Force)) {
                if ($file.Name -ieq '.credentials.json') { continue }
                $dest = Join-Path $to $file.FullName.Substring($base.Length + 1)
                New-Item -ItemType Directory -Path (Split-Path -Parent $dest) -Force | Out-Null
                Copy-Item -LiteralPath $file.FullName -Destination $dest -Force
            }
        }
    }
    Copy-FolderTrust -Source $Source -Target $Target -Cwd $Cwd
    Register-AccountFolder -Source $Source -Target $Target
}

function Copy-Transcript {
    # Copies the transcript (and its sibling <sid> folder) to Target under the same project dir.
    param(
        [Parameter(Mandatory)][hashtable]$Transcript,
        [Parameter(Mandatory)][string]$Target
    )
    $src = Get-Item -LiteralPath $Transcript.path
    $destDir = Join-Path (Join-Path $Target 'projects') $Transcript.project_dir_name
    if ((Get-ConfigDirKey $src.DirectoryName) -eq (Get-ConfigDirKey $destDir)) { return }
    New-Item -ItemType Directory -Path $destDir -Force | Out-Null
    Copy-Item -LiteralPath $src.FullName -Destination (Join-Path $destDir $src.Name) -Force
    $sib = Join-Path $src.DirectoryName $src.BaseName
    if (Test-Path -LiteralPath $sib -PathType Container) {
        $destSib = Join-Path $destDir $src.BaseName
        if (Test-Path -LiteralPath $destSib) { Remove-Item -LiteralPath $destSib -Recurse -Force }
        Copy-Item -LiteralPath $sib -Destination $destSib -Recurse -Force
    }
}

$script:ContinuePrompt = 'Continue where you left off.'
$script:SessionIdPattern = '^[0-9a-fA-F-]{36}\z'
$script:PromptMaxChars = 2000
$script:NoticeMinutes = 10
$script:NoticeWaitSeconds = 30
$script:LoginReportMinutes = 60
$script:PromptFileMinutes = 60

function Invoke-DeviceRpc {
    # Synchronous POST to a device RPC with this PC's token; returns the server's result.
    param([Parameter(Mandatory)][string]$Rpc, [Parameter(Mandatory)][hashtable]$Body)
    $cfg = Read-ReporterConfig
    if (-not $cfg) { throw 'reporter not configured' }
    $b = @{ p_token = $cfg.device_token }
    foreach ($k in $Body.Keys) { $b[$k] = $Body[$k] }
    $json = $b | ConvertTo-Json -Depth 6 -Compress
    # Windows PowerShell 5.1 may default to TLS 1.0/1.1, which Supabase refuses.
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    $headers = @{ apikey = $cfg.anon_key; Authorization = 'Bearer ' + $cfg.anon_key }
    $uri = ([string]$cfg.supabase_url).TrimEnd('/') + '/rest/v1/rpc/' + $Rpc
    return (Invoke-RestMethod -Uri $uri -Method Post -Headers $headers -TimeoutSec 15 `
        -ContentType 'application/json; charset=utf-8' -Body ([Text.Encoding]::UTF8.GetBytes($json)))
}

function ConvertTo-DisplayText {
    # Server text shown to the developer (never executed): no control characters, bounded length.
    param($Text, [int]$Max = 80)
    $s = ([string]$Text) -replace '[\p{Cc}]', ' '
    $s = $s.Trim()
    if ($s.Length -gt $Max) { $s = $s.Substring(0, $Max) }
    return $s
}

function ConvertTo-PsLiteral {
    # A PowerShell single-quoted string literal. PowerShell also reads the typographic single
    # quotes as quote characters, so every one of them is doubled too.
    param([string]$Value)
    $quotes = "['" + [char]0x2018 + [char]0x2019 + [char]0x201A + [char]0x201B + ']'
    return "'" + ($Value -replace $quotes, '$0$0') + "'"
}

function New-ResumeScript {
    # The fixed command the new window runs: go to the session's folder, select the account's
    # config folder (the default folder runs without CLAUDE_CONFIG_DIR) and resume the session.
    param([Parameter(Mandatory)][string]$Cwd, [Parameter(Mandatory)][string]$Folder, [Parameter(Mandatory)][string]$SessionId, [switch]$NoContinue)
    if ($SessionId -cnotmatch $script:SessionIdPattern) { throw 'bad session id' }
    $envPart = if (Test-DefaultConfigDir $Folder) { 'Remove-Item Env:\CLAUDE_CONFIG_DIR -ErrorAction SilentlyContinue' } else { '$env:CLAUDE_CONFIG_DIR=' + (ConvertTo-PsLiteral $Folder) }
    # -NoContinue: only resume, so nothing is sent to Claude until the developer types.
    if ($NoContinue) { return ('Set-Location -LiteralPath {0}; {1}; claude --resume {2}' -f (ConvertTo-PsLiteral $Cwd), $envPart, $SessionId) }
    return ('Set-Location -LiteralPath {0}; {1}; claude --resume {2} {3}' -f (ConvertTo-PsLiteral $Cwd), $envPart, $SessionId, (ConvertTo-PsLiteral $script:ContinuePrompt))
}

function Invoke-PrepareSwitch {
    # Message window "Prepare switch": copies the session to the target account's folder and
    # returns the command to paste in a new terminal. Refuses while the old session still runs.
    # The command has no prompt. Never throws.
    param(
        [Parameter(Mandatory)][string]$SessionId,
        [Parameter(Mandatory)][string]$Email,
        [Parameter(Mandatory)][string]$Label,
        [scriptblock]$Run,
        [scriptblock]$IsRunning = { param($Sid) Test-SessionRunning -SessionId $Sid }
    )
    try {
        if ($SessionId -cnotmatch $script:SessionIdPattern -or -not $Email.Trim() -or -not $Label.Trim()) { return @{ ok = $false; command = ''; reason = 'error' } }
        if (& $IsRunning $SessionId) { return @{ ok = $false; command = ''; reason = 'still_open' } }
        $t = Find-Transcript -SessionId $SessionId
        if (-not $t) { return @{ ok = $false; command = ''; reason = 'no_transcript' } }
        if (-not $t.cwd -or -not (Test-Path -LiteralPath $t.cwd -PathType Container)) { return @{ ok = $false; command = ''; reason = 'no_cwd' } }
        $source = Get-NormalFolder -Prefer (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $t.path)))
        $target = if ($Run) { Resolve-TargetFolder -Email $Email.Trim() -Label $Label -Run $Run } else { Resolve-TargetFolder -Email $Email.Trim() -Label $Label }
        if (Test-AccountFolder $target.folder) { Sync-AccountFolder -Source $source -Target $target.folder -Cwd $t.cwd }
        Copy-Transcript -Transcript $t -Target $target.folder
        $cmd = New-ResumeScript -Cwd $t.cwd -Folder $target.folder -SessionId $SessionId -NoContinue
        return @{ ok = $true; command = $cmd; reason = '' }
    } catch {
        try { Write-ReporterLog ('prepare switch: ' + $_.Exception.GetType().Name) } catch { }
        return @{ ok = $false; command = ''; reason = 'error' }
    }
}

function Find-ClaudeExe {
    # The native claude.exe on PATH, or $null. Prompts need it: the prompt reaches it through
    # PowerShell's --% verbatim arguments, which an npm claude.ps1 or claude.cmd shim would not
    # receive as one argument (and cmd.exe would parse).
    $c = @(Get-Command 'claude.exe' -CommandType Application -ErrorAction SilentlyContinue) | Select-Object -First 1
    if ($c) { return [string]$c.Source }
    return $null
}

function New-PromptResumeScript {
    # The fixed command the new window runs for a prompt request: stop at the first error, read the
    # prompt file into a variable and delete the file (first, so a failing step after it never
    # leaves the prompt on disk), go to the session's folder, select its config folder, then
    # resume the session with the prompt as one argument after `--` (a prompt starting with `-`
    # must not reach claude's option parser; the `--` sits after --% so PowerShell keeps it).
    # The prompt never becomes script text. Windows PowerShell 5.1 cannot pass every string to a
    # native program intact (it miscounts \" when deciding to add quotes), so the script quotes
    # the prompt itself by the Windows rules (\" for a quote, backslashes before a quote or the
    # end doubled) into an environment variable that --% inserts into the command line verbatim.
    # The --% part runs to the end of the line, so claude comes last. The script holds no double
    # quote (Start-ResumeWindow puts it in one double-quoted argument): [char]34 stands for it.
    param(
        [Parameter(Mandatory)][string]$SessionId,
        [Parameter(Mandatory)][string]$Folder,
        [Parameter(Mandatory)][string]$Cwd,
        [Parameter(Mandatory)][string]$PromptFile,
        [Parameter(Mandatory)][string]$Claude
    )
    if ($SessionId -cnotmatch $script:SessionIdPattern) { throw 'bad session id' }
    $envPart = if (Test-DefaultConfigDir $Folder) { 'Remove-Item Env:\CLAUDE_CONFIG_DIR -ErrorAction SilentlyContinue' } else { '$env:CLAUDE_CONFIG_DIR=' + (ConvertTo-PsLiteral $Folder) }
    $file = ConvertTo-PsLiteral $PromptFile
    return (@(
        '$ErrorActionPreference=''Stop'''
        ('$p=[IO.File]::ReadAllText(' + $file + ',[Text.Encoding]::UTF8)')
        ('Remove-Item -LiteralPath ' + $file + ' -ErrorAction SilentlyContinue')
        ('Set-Location -LiteralPath ' + (ConvertTo-PsLiteral $Cwd))
        $envPart
        '$q=[string][char]34'
        '$env:CLAUDE_MONITOR_PROMPT=$q+([regex]::Replace($p,''(\\*)''+$q,{param($m) $m.Groups[1].Value*2+''\''+$q}) -replace ''(\\+)\z'',''$1$1'')+$q'
        'Remove-Variable p,q'
        '$ErrorActionPreference=''Continue'''
        ('& ' + (ConvertTo-PsLiteral $Claude) + ' --resume ' + $SessionId + ' --% -- %CLAUDE_MONITOR_PROMPT%')
    ) -join '; ')
}

function Start-ResumeWindow {
    # Opens a visible PowerShell window running Script (process-scope Bypass, so an npm-installed
    # claude.ps1 also runs under a Restricted policy). Windows PowerShell 5.1 joins -ArgumentList
    # with spaces and no quoting, so the script goes in one double-quoted argument (it holds no
    # double quotes: paths cannot, the session id is hex and the prompt is fixed).
    # The window starts in USERPROFILE: Windows PowerShell 5.1 reads -WorkingDirectory as a wildcard
    # path (a cwd with [ or ] fails); the script itself goes to Cwd with Set-Location -LiteralPath.
    param([string]$Cwd, [Parameter(Mandatory)][string]$Script)
    Start-Process powershell -WorkingDirectory $env:USERPROFILE -ArgumentList '-NoExit', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-Command', ('"' + $Script + '"') | Out-Null
}

function Show-SwitchToast {
    # Windows notification through WinRT; any failure is ignored (the status line notice remains).
    param([string]$Title, [string]$Body)
    try {
        $null = [Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime]
        $null = [Windows.Data.Xml.Dom.XmlDocument, Windows.Data.Xml.Dom.XmlDocument, ContentType = WindowsRuntime]
        $xml = New-Object Windows.Data.Xml.Dom.XmlDocument
        $xml.LoadXml(('<toast><visual><binding template="ToastGeneric"><text>{0}</text><text>{1}</text></binding></visual></toast>' -f [Security.SecurityElement]::Escape($Title), [Security.SecurityElement]::Escape($Body)))
        $toast = New-Object Windows.UI.Notifications.ToastNotification $xml
        $appId = '{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\WindowsPowerShell\v1.0\powershell.exe'
        [Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier($appId).Show($toast)
    } catch { }
}

function Send-SwitchResult {
    # Reports one result; logs the id, status, reason and the server's answer only. 'not_found'
    # after a launch means the session already reported under the target (done): never retried.
    param([scriptblock]$Call, [long]$Id, [string]$Status, [string]$Reason)
    $answer = $null
    try { $answer = & $Call 'switch_result' @{ p_id = $Id; p_status = $Status; p_reason = $(if ($Reason) { $Reason } else { $null }) } }
    catch { $answer = 'error ' + $_.Exception.GetType().Name }
    try { Write-ReporterLog ('switch {0}: {1}{2} -> {3}' -f $Id, $Status, $(if ($Reason) { " ($Reason)" } else { '' }), [string]$answer) } catch { }
}

function New-PromptPlan {
    # A prompt request reopens the session where it is: the folder holding the transcript, with no
    # folder sync, transcript copy or trust change. That folder must be signed in to the request's
    # account (email, case-insensitive), else the request fails with not_signed_in before anything
    # is shown or stopped.
    param([Parameter(Mandatory)]$Request, [Parameter(Mandatory)][hashtable]$Plan, [scriptblock]$Run)
    $Plan.Kind = 'prompt'
    $sid = [string](Get-Prop $Request @('session_id'))
    $prompt = Get-Prop $Request @('prompt')
    $text = if ($prompt -is [string]) { $prompt.Trim() } else { '' }
    # Length in characters as the server counts them (a surrogate pair is one).
    $chars = $text.Length - [regex]::Matches($text, '[\uDC00-\uDFFF]').Count
    if ($sid -cnotmatch $script:SessionIdPattern -or $chars -lt 1 -or $chars -gt $script:PromptMaxChars) {
        $Plan.Fail = 'bad_request'
        return $Plan
    }
    $Plan.SessionId = $sid
    $Plan.Prompt = $text
    try {
        $t = Find-Transcript -SessionId $sid
        if (-not $t) { $Plan.Fail = 'no_transcript'; return $Plan }
        if (-not $t.cwd -or -not (Test-Path -LiteralPath $t.cwd -PathType Container)) { $Plan.Fail = 'no_cwd'; return $Plan }
        $Plan.Transcript = $t
        $Plan.Target = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $t.path))
    } catch {
        $Plan.Fail = 'no_transcript'
        return $Plan
    }
    $login = if ($Run) { Get-LoginStatus -ConfigDir $Plan.Target -Run $Run } else { Get-LoginStatus -ConfigDir $Plan.Target }
    $email = [string](Get-Prop $Request @('email'))
    if (-not $login.signed_in -or -not $login.email -or -not $email.Trim() -or ($login.email -ine $email.Trim())) {
        $Plan.Fail = 'not_signed_in'
        return $Plan
    }
    $Plan.Claude = Find-ClaudeExe
    if (-not $Plan.Claude) { $Plan.Fail = 'launch_error'; return $Plan }
    $Plan.NeedsSignIn = $false
    $Plan.Warn = $true
    $Plan.Title = ConvertTo-DisplayText (Get-Prop $Request @('title'))
    if (-not $Plan.Title) { $Plan.Title = 'this session' }
    return $Plan
}

function New-SwitchPlan {
    # Checks one request and decides where it goes: transcript, cwd, normal (source) folder, target
    # folder and whether the developer is warned first. Returns $null for a request without a valid
    # id (skipped), else a plan; a plan with Fail set only reports that failure. A request with
    # kind 'prompt' gets a prompt plan (New-PromptPlan); one without kind is a switch. Never throws.
    param([Parameter(Mandatory)]$Request, [scriptblock]$Run)
    $id = [long]0
    if (-not [long]::TryParse([string](Get-Prop $Request @('id')), [ref]$id)) {
        try { Write-ReporterLog 'switch: request without a valid id skipped' } catch { }
        return $null
    }
    $plan = @{ Id = $id; Fail = $null; Kind = 'switch' }
    $kind = Get-Prop $Request @('kind')
    if ($null -eq $kind) { $kind = 'switch' }
    if ($kind -isnot [string] -or $kind -cnotin 'switch', 'prompt') { $plan.Fail = 'bad_request'; return $plan }
    if ($kind -ceq 'prompt') {
        try { return (New-PromptPlan -Request $Request -Plan $plan -Run $Run) }
        catch {
            try { Write-ReporterLog ('switch {0}: {1}' -f $id, $_.Exception.GetType().Name) } catch { }
            $plan.Fail = 'launch_error'
            return $plan
        }
    }
    $sid = [string](Get-Prop $Request @('session_id'))
    $mode = [string](Get-Prop $Request @('mode'))
    $email = [string](Get-Prop $Request @('email'))
    $label = [string](Get-Prop $Request @('label'))
    if ($sid -cnotmatch $script:SessionIdPattern -or $mode -notin 'auto', 'developer' -or -not $email.Trim() -or -not $label.Trim()) {
        $plan.Fail = 'bad_request'
        return $plan
    }
    $plan.SessionId = $sid
    try {
        $t = Find-Transcript -SessionId $sid
        if (-not $t) { $plan.Fail = 'no_transcript'; return $plan }
        if (-not $t.cwd -or -not (Test-Path -LiteralPath $t.cwd -PathType Container)) { $plan.Fail = 'no_cwd'; return $plan }
        # Settings and trust come from the developer's normal folder, preferring the one holding
        # the transcript (<folder>\projects\<project dir>\<sid>.jsonl) when it is a normal folder.
        $plan.Transcript = $t
        $plan.Source = Get-NormalFolder -Prefer (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $t.path)))
    } catch {
        $plan.Fail = 'no_transcript'
        return $plan
    }
    try {
        $target = if ($Run) { Resolve-TargetFolder -Email $email.Trim() -Label $label -Run $Run } else { Resolve-TargetFolder -Email $email.Trim() -Label $label }
    } catch {
        try { Write-ReporterLog ('switch {0}: {1}' -f $id, $_.Exception.GetType().Name) } catch { }
        $plan.Fail = 'launch_error'
        return $plan
    }
    $plan.Target = $target.folder
    $plan.NeedsSignIn = -not $target.signed_in
    $plan.Warn = ($mode -eq 'developer' -or $plan.NeedsSignIn)
    $plan.Label = ConvertTo-DisplayText $label 40
    $plan.Title = ConvertTo-DisplayText (Get-Prop $Request @('title'))
    if (-not $plan.Title) { $plan.Title = 'this session' }
    return $plan
}

function Save-PlanNotice {
    # The status-line notice of the session being moved (sign in, or just a new window).
    param([Parameter(Mandatory)][hashtable]$Plan, [datetime]$Now)
    if ($Plan.Kind -eq 'prompt') {
        # The new window runs in the same folder, so the notice names no folder to hide it in:
        # Save-SessionPrompt drops it when the new window opens.
        $notice = [string][char]0x26A0 + ' Joe sent a prompt to this session: it will reopen in a new window'
        try { Save-SessionNotice -SessionId $Plan.SessionId -Text $notice -Until $Now.AddMinutes($script:NoticeMinutes) } catch { }
        return
    }
    $tail = if ($Plan.NeedsSignIn) { 'sign in when the new window opens' } else { 'it will reopen in a new window' }
    $notice = [string][char]0x26A0 + (' Joe is moving this session to {0}: {1}' -f $Plan.Label, $tail)
    try { Save-SessionNotice -SessionId $Plan.SessionId -Text $notice -Until $Now.AddMinutes($script:NoticeMinutes) -Folder $Plan.Target } catch { }
}

function Get-PlanToast {
    param([Parameter(Mandatory)][hashtable]$Plan)
    if ($Plan.Kind -eq 'prompt') { return ('Joe sent a prompt to "{0}". It will reopen in a new window.' -f $Plan.Title) }
    $tail = if ($Plan.NeedsSignIn) { 'Sign in when the new window opens.' } else { 'It will reopen in a new window.' }
    return ('Joe is moving "{0}" to {1}. {2}' -f $Plan.Title, $Plan.Label, $tail)
}

function Invoke-SwitchWarning {
    # Warns the developer once for a set of plans: every session's notice first, then at most one
    # toast (a sign-in one wins) and one 30 s wait. Plans that need no warning are ignored.
    param([hashtable[]]$Plans, [scriptblock]$Notify, [scriptblock]$Sleep, [datetime]$Now)
    $warn = @($Plans | Where-Object { $null -ne $_ -and -not $_.Fail -and $_.Warn })
    if ($warn.Count -eq 0) { return }
    foreach ($p in $warn) { Save-PlanNotice -Plan $p -Now $Now }
    $first = @($warn | Where-Object { $_.NeedsSignIn }) + $warn | Select-Object -First 1
    try { & $Notify 'Claude monitor' (Get-PlanToast $first) } catch { }
    try { & $Sleep $script:NoticeWaitSeconds } catch { }
}

function Complete-Prompt {
    # Runs a prompt plan: stop of the old process, prompt file, session state, new window in the
    # same folder, result. The prompt file is removed again if the window cannot be opened.
    param([Parameter(Mandatory)][hashtable]$Plan, [scriptblock]$Call, [scriptblock]$Launch, [scriptblock]$Stop)
    $t = $Plan.Transcript
    $file = $null
    try {
        $stopped = try { & $Stop $Plan.SessionId } catch { 'still_running' }
        if ([string]$stopped -eq 'still_running') { throw 'old process still running' }
        $dir = Join-Path (Get-ReporterHome) 'prompts'
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        $file = Join-Path $dir ('{0}.txt' -f $Plan.Id)
        [IO.File]::WriteAllText($file, $Plan.Prompt, (New-Object Text.UTF8Encoding $false))
        Save-SessionPrompt -SessionId $Plan.SessionId -RequestId $Plan.Id -OpenedAt (Get-Date)
        & $Launch $t.cwd (New-PromptResumeScript -SessionId $Plan.SessionId -Folder $Plan.Target -Cwd $t.cwd -PromptFile $file -Claude $Plan.Claude)
    } catch {
        try { Write-ReporterLog ('switch {0}: {1}' -f $Plan.Id, $_.Exception.GetType().Name) } catch { }
        if ($file) { try { Remove-Item -LiteralPath $file -Force -ErrorAction Stop } catch { } }
        Send-SwitchResult -Call $Call -Id $Plan.Id -Status 'failed' -Reason 'launch_error'
        return
    }
    Send-SwitchResult -Call $Call -Id $Plan.Id -Status 'started'
}

function Complete-Switch {
    # Runs a plan: account folder refresh, stop of the old process, transcript copy, new window,
    # result. Never throws.
    param([Parameter(Mandatory)][hashtable]$Plan, [scriptblock]$Call, [scriptblock]$Launch, [scriptblock]$Stop)
    if ($Plan.Fail) { Send-SwitchResult -Call $Call -Id $Plan.Id -Status 'failed' -Reason $Plan.Fail; return }
    if ($Plan.Kind -eq 'prompt') { Complete-Prompt -Plan $Plan -Call $Call -Launch $Launch -Stop $Stop; return }
    $t = $Plan.Transcript
    try {
        # A normal-folder target (switching back to the developer's own account) only gets the transcript.
        if (Test-AccountFolder $Plan.Target) { Sync-AccountFolder -Source $Plan.Source -Target $Plan.Target -Cwd $t.cwd }
        # Stop before copying: the old process may still be writing the transcript. If it will not
        # stop, nothing is copied or launched (two live windows would diverge).
        $stopped = try { & $Stop $Plan.SessionId } catch { 'still_running' }
        if ([string]$stopped -eq 'still_running') { throw 'old process still running' }
        Copy-Transcript -Transcript $t -Target $Plan.Target
        & $Launch $t.cwd (New-ResumeScript -Cwd $t.cwd -Folder $Plan.Target -SessionId $Plan.SessionId)
    } catch {
        try { Write-ReporterLog ('switch {0}: {1}' -f $Plan.Id, $_.Exception.GetType().Name) } catch { }
        Send-SwitchResult -Call $Call -Id $Plan.Id -Status 'failed' -Reason 'launch_error'
        return
    }
    Send-SwitchResult -Call $Call -Id $Plan.Id -Status $(if ($Plan.NeedsSignIn) { 'needs_sign_in' } else { 'started' })
}

function Invoke-Switch {
    # Moves one session to the request's account: checks, optional notice and wait, account folder
    # refresh, stop of the old process, transcript copy, new window, result. Never throws.
    param(
        [Parameter(Mandatory)]$Request,
        [scriptblock]$Call = { param($Rpc, $Body) Invoke-DeviceRpc -Rpc $Rpc -Body $Body },
        [scriptblock]$Launch = { param($Cwd, $Script) Start-ResumeWindow -Cwd $Cwd -Script $Script },
        [scriptblock]$Notify = { param($Title, $Body) Show-SwitchToast -Title $Title -Body $Body },
        [scriptblock]$Sleep = { param($Seconds) Start-Sleep -Seconds $Seconds },
        [scriptblock]$Stop = { param($SessionId) Stop-SessionProcess -SessionId $SessionId },
        [scriptblock]$Run,
        [datetime]$Now = (Get-Date)
    )
    $plan = New-SwitchPlan -Request $Request -Run $Run
    if ($null -eq $plan) { return }
    Invoke-SwitchWarning -Plans @($plan) -Notify $Notify -Sleep $Sleep -Now $Now
    Complete-Switch -Plan $plan -Call $Call -Launch $Launch -Stop $Stop
}

function Send-LoginReport {
    # Reports which accounts this PC is signed in to (emails and end dates only).
    param([scriptblock]$Call, [scriptblock]$Run, [datetime]$Now)
    $rows = if ($Run) { Get-LoginReport -Run $Run } else { Get-LoginReport }
    $logins = @($rows | ForEach-Object { [ordered]@{ email = $_.email; signed_in = [bool]$_.signed_in; ends_at = $_.ends_at } })
    $file = Join-Path (Get-ReporterHome) 'state\switch.json'
    try {
        New-Item -ItemType Directory -Path (Split-Path -Parent $file) -Force | Out-Null
        [IO.File]::WriteAllText($file, (@{ logins_sent_at = $Now.ToUniversalTime().ToString('o') } | ConvertTo-Json -Compress), (New-Object Text.UTF8Encoding $false))
    } catch { }
    $answer = $null
    try { $answer = & $Call 'report_logins' @{ p_logins = $logins } } catch { $answer = 'error ' + $_.Exception.GetType().Name }
    try { Write-ReporterLog ('logins: {0} -> {1}' -f $logins.Count, [string]$answer) } catch { }
}

function Test-LoginReportDue {
    # Local throttle: at most one login report per hour unless right after a switch.
    param([datetime]$Now)
    $file = Join-Path (Get-ReporterHome) 'state\switch.json'
    if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { return $true }
    try {
        $j = Get-Content -LiteralPath $file -Raw -ErrorAction Stop | ConvertFrom-Json
        $last = [datetime]::Parse([string]$j.logins_sent_at, $null, [Globalization.DateTimeStyles]::RoundtripKind)
        return (($Now.ToUniversalTime() - $last.ToUniversalTime()).TotalMinutes -ge $script:LoginReportMinutes)
    } catch { return $true }
}

function Remove-StalePromptFiles {
    # Prompt files a launch never read (the window failed to start, or was closed at once) are
    # deleted after 60 minutes. Never throws.
    param([datetime]$Now)
    try {
        $dir = Join-Path (Get-ReporterHome) 'prompts'
        if (-not (Test-Path -LiteralPath $dir -PathType Container)) { return }
        $cutoff = $Now.ToUniversalTime().AddMinutes(-$script:PromptFileMinutes)
        foreach ($f in @(Get-ChildItem -LiteralPath $dir -Filter '*.txt' -File -Force -ErrorAction Stop)) {
            if ($f.Extension -ine '.txt' -or $f.LastWriteTimeUtc -ge $cutoff) { continue }
            try { Remove-Item -LiteralPath $f.FullName -Force -ErrorAction Stop } catch { }
        }
    } catch { }
}

function Invoke-SwitchPoll {
    # One run of the scheduled task: fetch this PC's answer. Switch and prompt requests are turned
    # off (logged, never run). Developer messages are written to local files and the message window
    # is started (no extra network call). Sign-ins are reported when the server asks (at most
    # hourly). The /notify-<pc> command files follow the server's PC list. Then, when the server
    # offers a reporter version Joe published, the approved self-update runs. Never throws.
    param(
        [scriptblock]$Call = { param($Rpc, $Body) Invoke-DeviceRpc -Rpc $Rpc -Body $Body },
        [datetime]$Now = (Get-Date),
        [scriptblock]$Run,
        [scriptblock]$StartMessage = { param($Id) Start-MessageWindow -Id $Id },
        [scriptblock]$SyncCommands = { param($Targets) Sync-NotifyCommands -Targets $Targets },
        [scriptblock]$Update = { param($Offer, $Call) Invoke-ReporterUpdate -Offer $Offer -Call $Call -Folders (Get-NormalFolders) }
    )
    Remove-StalePromptFiles -Now $Now
    Save-PollStamp -Now $Now
    try {
        try { $r = & $Call 'next_switch' @{} } catch { Write-ReporterLog ('switch poll: ' + $_.Exception.GetType().Name); return }
        $err = Get-Prop $r @('error')
        if ($err) { Write-ReporterLog ('switch poll: ' + (ConvertTo-DisplayText $err 40)); return }
        if ((Get-Prop $r @('logins_due')) -eq $true -and (Test-LoginReportDue -Now $Now)) {
            Send-LoginReport -Call $Call -Run $Run -Now $Now
        }
        if (@(Get-Prop $r @('requests') | Where-Object { $null -ne $_ }).Count -gt 0) { Write-ReporterLog 'switch: turned off' }
        Sync-Messages -Messages @(Get-Prop $r @('messages') | Where-Object { $null -ne $_ }) -History @(Get-Prop $r @('history') | Where-Object { $null -ne $_ }) -Now $Now -Start $StartMessage
        # The /notify-<pc> commands, only when the server sent the PC list (an empty list removes them).
        if ($null -ne $r -and $null -ne $r.PSObject.Properties['targets'] -and $null -ne $r.targets) {
            try { & $SyncCommands @($r.targets | Where-Object { $null -ne $_ }) } catch { try { Write-ReporterLog ('notify commands: ' + $_.Exception.GetType().Name) } catch { } }
        }
        $offer = Get-Prop $r @('update')
        if ($null -ne $offer) { & $Update $offer $Call }
    } catch {
        try { Write-ReporterLog ('switch poll error: ' + $_.Exception.GetType().Name) } catch { }
    }
}

Export-ModuleMember -Function Get-AccountsRoot, ConvertTo-SafeLabel, Get-LoginStatus, Get-KnownFolders, Get-LoginReport, Resolve-TargetFolder, Find-Transcript, Sync-AccountFolder, Copy-Transcript, Invoke-DeviceRpc, Invoke-Switch, Invoke-SwitchPoll, Invoke-PrepareSwitch, Show-SwitchToast
