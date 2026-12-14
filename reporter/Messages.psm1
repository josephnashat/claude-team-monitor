Set-StrictMode -Version Latest
# Messages from the developer (Joe) and, since 1.4.0, from other PCs (/notify-<pc>): the poll writes
# each open message to a local file (plus the recent conversation in history.json) and starts
# the message window. Nothing runs when there are no messages and no files. Message text is never
# logged. Imports ClaudeMonitor.psm1 only (Switch.psm1 imports this module, not the reverse).

Import-Module (Join-Path $PSScriptRoot 'ClaudeMonitor.psm1')

$script:LaterMinutes = 30
$script:MessageKinds = @('task', 'switch', 'note', 'notify')
$script:GuidPattern = '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'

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
    foreach ($f in 'created_at', 'session_id', 'email', 'label', 'title', 'from', 'from_id') {
        $v = Get-Prop $Message @($f)
        $rec[$f] = if ($v -is [string]) { $v } else { $null }
    }
    # A sender is a PC only with both a name and a valid id; otherwise the message is from Joe.
    if (-not $rec.from -or -not $rec.from_id -or $rec.from_id -cnotmatch $script:GuidPattern) { $rec.from = $null; $rec.from_id = $null }
    return $rec
}

function ConvertTo-HistoryRecord {
    # One earlier message of the conversation (next_switch "history") as an ordered hashtable, or
    # $null. from/from_id null = from Joe; mine = this PC sent it.
    param($Item)
    $id = ConvertTo-MessageId (Get-Prop $Item @('id'))
    if ($null -eq $id) { return $null }
    $text = Get-Prop $Item @('text')
    if ($text -isnot [string] -or $text.Length -eq 0) { return $null }
    $rec = [ordered]@{ id = $id; mine = ((Get-Prop $Item @('mine')) -eq $true); text = $text }
    foreach ($f in 'at', 'from', 'from_id', 'to', 'to_id', 'kind', 'reply', 'replied_at') {
        $v = Get-Prop $Item @($f)
        $rec[$f] = if ($v -is [string] -and $v.Length -gt 0) { $v } else { $null }
    }
    return $rec
}

function Get-MessageThread {
    # The history items of the conversation a message belongs to, oldest first (server order).
    # From Joe: Joe's earlier messages to this PC. From a PC: what that PC sent here plus what this
    # PC sent to it. The message itself is left out.
    param($Message, [object[]]$History = @())
    $other = Get-Prop $Message @('from_id')
    $selfId = Get-Prop $Message @('id')
    $out = @()
    foreach ($h in @($History)) {
        if ($null -eq $h) { continue }
        if ($null -ne $selfId -and [long](Get-Prop $h @('id')) -eq [long]$selfId) { continue }
        $mine = ((Get-Prop $h @('mine')) -eq $true)
        $from = Get-Prop $h @('from_id')
        $to = Get-Prop $h @('to_id')
        if (-not $other) {
            if (-not $mine -and -not $from) { $out += $h }
        } elseif ((-not $mine -and $from -and $from -ieq $other) -or ($mine -and $to -and $to -ieq $other)) {
            $out += $h
        }
    }
    # A reply to a /notify message is stored twice: as the reply of that message and as a note
    # back to its sender. Show it once, under the message it answers.
    $replies = New-Object Collections.Hashtable ([StringComparer]::Ordinal)
    foreach ($h in $out) { $r = Get-Prop $h @('reply'); if ($r -is [string] -and $r) { $replies[$r] = $true } }
    if ($replies.Count -gt 0) {
        $out = @($out | Where-Object { -not ((Get-Prop $_ @('kind')) -ceq 'note' -and (Get-Prop $_ @('from_id')) -and $replies.ContainsKey([string](Get-Prop $_ @('text')))) })
    }
    return $out
}

function Format-MessageTime {
    param([string]$At)
    if (-not $At) { return '' }
    try { return [datetime]::Parse($At, $null, [Globalization.DateTimeStyles]::RoundtripKind).ToLocalTime().ToString('ddd HH:mm') } catch { return '' }
}

function Format-MessageThread {
    # Plain text for the window's read-only conversation box (shown in a TextBox, never parsed).
    param([object[]]$Items = @())
    $lines = New-Object Collections.Generic.List[string]
    foreach ($h in @($Items)) {
        $mine = ((Get-Prop $h @('mine')) -eq $true)
        $who = if ($mine) { 'You' } elseif (Get-Prop $h @('from')) { [string](Get-Prop $h @('from')) } else { 'Joe' }
        $when = Format-MessageTime ([string](Get-Prop $h @('at')))
        if ($lines.Count -gt 0) { $lines.Add('') }
        $lines.Add($(if ($mine -and (Get-Prop $h @('to'))) { $who + ' to ' + [string](Get-Prop $h @('to')) } else { $who }) + $(if ($when) { ' - ' + $when } else { '' }) + ':')
        $lines.Add(([string](Get-Prop $h @('text')) -replace '\r?\n', "`r`n"))
        $reply = Get-Prop $h @('reply')
        if ($reply) {
            $by = if ($mine) { $(if (Get-Prop $h @('to')) { [string](Get-Prop $h @('to')) } else { 'They' }) } else { 'You' }
            $rw = Format-MessageTime ([string](Get-Prop $h @('replied_at')))
            $lines.Add('  > ' + $by + ' replied' + $(if ($rw) { ' (' + $rw + ')' } else { '' }) + ': ' + ([string]$reply -replace '\r?\n', "`r`n"))
        }
    }
    return ($lines -join "`r`n")
}

function Get-MessageHeader {
    # Window title for a message: "Message from <PC>", "Reply from <PC>" (a note from a PC: the
    # answer to this PC's /notify) or "Message from Joe".
    param($Message)
    $from = Get-Prop $Message @('from')
    if (-not $from) { return 'Message from Joe' }
    if ((Get-Prop $Message @('kind')) -ceq 'note') { return ('Reply from ' + $from) }
    return ('Message from ' + $from)
}

function Test-MessageAcknowledgeOnly {
    # A reply coming back from a PC (kind note with a sender): only OK, no reply box.
    param($Message)
    return ((Get-Prop $Message @('kind')) -ceq 'note' -and [bool](Get-Prop $Message @('from')))
}

function Get-MessageHistoryFile {
    return (Join-Path (Get-MessageDir) 'history.json')
}

function Read-MessageHistory {
    # The saved conversation (history.json) as records, or an empty list.
    try {
        $file = Get-MessageHistoryFile
        if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { return @() }
        $j = [IO.File]::ReadAllText($file, [Text.Encoding]::UTF8) | ConvertFrom-Json
        return @(@($j) | ForEach-Object { ConvertTo-HistoryRecord $_ } | Where-Object { $null -ne $_ })
    } catch { return @() }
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

function Save-MessageLaterOnClose {
    # Closing the window with X (not through a button) behaves like Later, so the poll does not
    # reopen it a minute later. Returns $true when it wrote the later file.
    param([Parameter(Mandatory)][long]$Id, [bool]$Closing, [string]$CloseReason, [Parameter(Mandatory)][datetime]$Now)
    if ($Closing -or $CloseReason -ne 'UserClosing') { return $false }
    try { Save-MessageLater -Id $Id -Now $Now; return $true } catch { return $false }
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
        [object[]]$History = @(),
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
            if ($f.Name -ieq 'history.json') { if ($records.Count -eq 0) { try { Remove-Item -LiteralPath $f.FullName -Force -ErrorAction Stop } catch { } }; continue }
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
        # The conversation for the window: rewritten only when it changed.
        $hist = @($History | ForEach-Object { ConvertTo-HistoryRecord $_ } | Where-Object { $null -ne $_ })
        $hfile = Get-MessageHistoryFile
        $hjson = ConvertTo-Json -InputObject ([object[]]$hist) -Depth 4 -Compress
        $old = $null
        if (Test-Path -LiteralPath $hfile -PathType Leaf) { try { $old = [IO.File]::ReadAllText($hfile, [Text.Encoding]::UTF8) } catch { } }
        if ($hist.Count -eq 0) {
            if (Test-Path -LiteralPath $hfile -PathType Leaf) { try { Remove-Item -LiteralPath $hfile -Force -ErrorAction Stop } catch { } }
        } elseif ($old -cne $hjson) {
            $tmp = $hfile + '.tmp'
            [IO.File]::WriteAllText($tmp, $hjson, (New-Object Text.UTF8Encoding $false))
            Move-Item -LiteralPath $tmp -Destination $hfile -Force
        }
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

function Invoke-MessageRpc {
    # One device RPC. Any throw or non-text answer is 'error'. Logs the id and result only.
    param([string]$Rpc, [hashtable]$Body, [scriptblock]$Call)
    $answer = 'error'
    try {
        $r = & $Call $Rpc $Body
        if ($r -is [string] -and $r) { $answer = $r }
    } catch { $answer = 'error' }
    try { Write-ReporterLog ('message {0}: {1} -> {2}' -f $Body.p_id, $Rpc, $answer) } catch { }
    return $answer
}

$script:DefaultMessageCall = { param($Rpc, $Body) Invoke-RpcCall -Config (Read-ReporterConfig) -Rpc $Rpc -Body $Body -TimeoutSec 15 }

function Send-MessageSeen {
    # Tells the server the developer saw the message (once, when the window is shown).
    param([Parameter(Mandatory)][long]$Id, [scriptblock]$Call = $script:DefaultMessageCall)
    return (Invoke-MessageRpc -Rpc 'message_seen' -Body @{ p_id = $Id } -Call $Call)
}

function Send-MessageReply {
    # Sends the reply and/or Done. 'ok' or 'closed' removes the local files (nothing more to do);
    # anything else keeps them so the developer can try again.
    param(
        [Parameter(Mandatory)][long]$Id,
        [AllowEmptyString()][string]$Reply = '',
        [Parameter(Mandatory)][bool]$Done,
        [scriptblock]$Call = $script:DefaultMessageCall
    )
    $text = if ($Reply.Trim().Length -gt 0) { $Reply } else { $null }
    $answer = Invoke-MessageRpc -Rpc 'message_reply' -Body @{ p_id = $Id; p_reply = $text; p_done = $Done } -Call $Call
    if ($answer -ne 'ok' -and $answer -ne 'closed' -and $answer -ne 'bad_reply') { $answer = 'error' }
    if ($answer -eq 'ok' -or $answer -eq 'closed') { Remove-MessageFiles -Id $Id }
    return $answer
}

function Get-MessageKindLabel {
    param([string]$Kind)
    switch ($Kind) {
        'task' { return 'Task' }
        'switch' { return 'Switch account' }
        'notify' { return 'Message' }
        default { return 'Note' }
    }
}

Export-ModuleMember -Function ConvertTo-HistoryRecord, Get-MessageThread, Format-MessageThread, Get-MessageHeader, Test-MessageAcknowledgeOnly, Read-MessageHistory, Get-MessageDir, Sync-Messages, Read-MessageFile, Save-MessageLater, Save-MessageLaterOnClose, Remove-MessageFiles, Test-MessageWindowRunning, Start-MessageWindow, Save-MessageWindowPid, Remove-MessageWindowPid, Send-MessageSeen, Send-MessageReply, Get-MessageKindLabel
