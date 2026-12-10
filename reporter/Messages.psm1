Set-StrictMode -Version Latest
# Messages from the developer (Joe): the poll writes each open message to a local file and starts
# the message window. Nothing runs when there are no messages and no files. Message text is never
# logged. Imports ClaudeMonitor.psm1 only (Switch.psm1 imports this module, not the reverse).

Import-Module (Join-Path $PSScriptRoot 'ClaudeMonitor.psm1')

$script:LaterMinutes = 30
$script:MessageKinds = @('task', 'switch', 'note')

function Get-MessageDir {
    return (Join-Path (Get-ReporterHome) 'state\messages')
}

function ConvertTo-MessageId {
    # A message id as [long], or $null when it is not a whole positive number.
    param($Value)
    if ($Value -is [string] -or $null -eq $Value) { return $null }
    if ($Value -isnot [int] -and $Value -isnot [long] -and $Value -isnot [double] -and $Value -isnot [decimal]) { return $null }
    try {
        if ($Value -le 0 -or $Value -ne [math]::Floor($Value)) { return $null }
        return [long]$Value
    } catch { return $null }
}

function ConvertTo-MessageRecord {
    # A valid message as an ordered hashtable of the fields the window uses, or $null.
    param($Message)
    $id = ConvertTo-MessageId (Get-Prop $Message @('id'))
    if ($null -eq $id) { return $null }
    $kind = Get-Prop $Message @('kind')
    if ($kind -isnot [string] -or $script:MessageKinds -cnotcontains $kind) { return $null }
    $text = Get-Prop $Message @('text')
    if ($text -isnot [string] -or $text.Length -eq 0) { return $null }
    $rec = [ordered]@{ id = $id; kind = $kind; text = $text }
    foreach ($f in 'created_at', 'session_id', 'email', 'label', 'title') {
        $v = Get-Prop $Message @($f)
        $rec[$f] = if ($v -is [string]) { $v } else { $null }
    }
    return $rec
}

function Read-MessageFile {
    param([Parameter(Mandatory)][long]$Id)
    try {
        $file = Join-Path (Get-MessageDir) ('{0}.json' -f $Id)
        if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { return $null }
        $j = [IO.File]::ReadAllText($file, [Text.Encoding]::UTF8) | ConvertFrom-Json
        $rec = ConvertTo-MessageRecord $j
        if ($null -eq $rec -or [long]$rec.id -ne $Id) { return $null }
        return $rec
    } catch { return $null }
}

function Save-MessageLater {
    # "Later": the poll will not reopen this message for 30 minutes.
    param([Parameter(Mandatory)][long]$Id, [Parameter(Mandatory)][datetime]$Now)
    $dir = Get-MessageDir
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $dir ('{0}.later' -f $Id)), $Now.ToUniversalTime().ToString('o'), (New-Object Text.UTF8Encoding $false))
}

function Remove-MessageFiles {
    param([Parameter(Mandatory)][long]$Id)
    $dir = Get-MessageDir
    foreach ($ext in 'json', 'later') {
        try { Remove-Item -LiteralPath (Join-Path $dir ('{0}.{1}' -f $Id, $ext)) -Force -ErrorAction Stop } catch { }
    }
}

function Test-MessageHidden {
    # True while a "Later" press is less than 30 minutes old.
    param([long]$Id, [datetime]$Now)
    $file = Join-Path (Get-MessageDir) ('{0}.later' -f $Id)
    if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { return $false }
    try {
        $t = [datetime]::Parse(([IO.File]::ReadAllText($file, [Text.Encoding]::UTF8)).Trim(), $null, [Globalization.DateTimeStyles]::RoundtripKind)
        return (($Now.ToUniversalTime() - $t.ToUniversalTime()).TotalMinutes -lt $script:LaterMinutes)
    } catch { return $false }
}

function Get-MessageWindowPidFile {
    return (Join-Path (Get-MessageDir) 'window.pid')
}

function Save-MessageWindowPid {
    # The window calls this on start: records its PID and start time (like Save-SessionProcess).
    param([int]$ProcId = $PID, [scriptblock]$GetProcess = { param($ProcId) Get-ProcessInfo -ProcId $ProcId })
    try {
        $p = & $GetProcess $ProcId
        if (-not $p) { return }
        $started = ConvertTo-ProcessStart $p.CreationDate
        if (-not $started) { return }
        New-Item -ItemType Directory -Path (Get-MessageDir) -Force | Out-Null
        $json = @{ pid = [int]$ProcId; started = $started } | ConvertTo-Json -Compress
        [IO.File]::WriteAllText((Get-MessageWindowPidFile), $json, (New-Object Text.UTF8Encoding $false))
    } catch { }
}

function Remove-MessageWindowPid {
    try { Remove-Item -LiteralPath (Get-MessageWindowPidFile) -Force -ErrorAction Stop } catch { }
}

function Test-MessageWindowRunning {
    # True only if window.pid names a process that still exists with the recorded start time
    # (a reused PID does not count).
    param([scriptblock]$GetProcess = { param($ProcId) Get-ProcessInfo -ProcId $ProcId })
    try {
        $file = Get-MessageWindowPidFile
        if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { return $false }
        $saved = [IO.File]::ReadAllText($file, [Text.Encoding]::UTF8) | ConvertFrom-Json
        $p = & $GetProcess ([int]$saved.pid)
        if (-not $p) { return $false }
        $now = ConvertTo-ProcessStart $p.CreationDate
        if (-not $now) { return $false }
        $a = [datetime]::Parse($now, $null, [Globalization.DateTimeStyles]::RoundtripKind)
        $b = [datetime]::Parse([string]$saved.started, $null, [Globalization.DateTimeStyles]::RoundtripKind)
        return ($a.ToUniversalTime().Ticks -eq $b.ToUniversalTime().Ticks)
    } catch { return $false }
}

function Start-MessageWindow {
    param([Parameter(Mandatory)][long]$Id)
    $script_ = Join-Path (Get-ReporterHome) 'message-window.ps1'
    Start-Process powershell -WindowStyle Hidden -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-STA', '-File', ('"' + $script_ + '"'), '-Id', $Id | Out-Null
}

function Sync-Messages {
    # Makes the local message files match the server's open list, then starts the window for the
    # oldest message that is not hidden by "Later" (only if no window is open). Never throws.
    param(
        [object[]]$Messages = @(),
        [Parameter(Mandatory)][datetime]$Now,
        [scriptblock]$Start = { param($Id) Start-MessageWindow -Id $Id },
        [scriptblock]$IsRunning = { Test-MessageWindowRunning }
    )
    try {
        $records = @($Messages | ForEach-Object { ConvertTo-MessageRecord $_ } | Where-Object { $null -ne $_ })
        $dir = Get-MessageDir
        # Idle: no messages and no folder, so nothing else to do.
        if ($records.Count -eq 0 -and -not (Test-Path -LiteralPath $dir -PathType Container)) { return }
        $keep = @{}
        foreach ($rec in $records) { $keep[[string][long]$rec.id] = $true }
        if ($records.Count -gt 0) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        foreach ($f in @(Get-ChildItem -LiteralPath $dir -File -Force -ErrorAction SilentlyContinue)) {
            if ($f.Extension -ine '.json' -and $f.Extension -ine '.later') { continue }
            if ($f.BaseName -notmatch '^[0-9]+$' -or $keep.ContainsKey($f.BaseName)) { continue }
            try { Remove-Item -LiteralPath $f.FullName -Force -ErrorAction Stop } catch { }
        }
        foreach ($rec in $records) {
            $file = Join-Path $dir ('{0}.json' -f $rec.id)
            if (Test-Path -LiteralPath $file -PathType Leaf) { continue }
            $tmp = $file + '.tmp'
            [IO.File]::WriteAllText($tmp, ($rec | ConvertTo-Json -Compress), (New-Object Text.UTF8Encoding $false))
            Move-Item -LiteralPath $tmp -Destination $file -Force
        }
        if ($records.Count -eq 0) { return }
        if (& $IsRunning) { return }
        foreach ($rec in $records) {
            if (Test-MessageHidden -Id ([long]$rec.id) -Now $Now) { continue }
            & $Start ([long]$rec.id)
            try { Write-ReporterLog ('message {0}: window started' -f $rec.id) } catch { }
            return
        }
    } catch {
        try { Write-ReporterLog ('messages: ' + $_.Exception.GetType().Name) } catch { }
    }
}

Export-ModuleMember -Function Get-MessageDir, Sync-Messages, Read-MessageFile, Save-MessageLater, Remove-MessageFiles, Test-MessageWindowRunning, Start-MessageWindow, Save-MessageWindowPid, Remove-MessageWindowPid
