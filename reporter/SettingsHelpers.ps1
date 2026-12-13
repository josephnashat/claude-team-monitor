# Shared by install.ps1 / uninstall.ps1 (dot-sourced; not copied to the reporter home).

$script:HookEvents = [ordered]@{
    SessionStart     = 'session_start'
    UserPromptSubmit = 'prompt'
    Stop             = 'stop'
    StopFailure      = 'stop_failure'
    SessionEnd       = 'session_end'
}

function ConvertTo-FwdPath { param([string]$Path) return $Path.Replace([string][char]92, '/') }

function Test-OwnedCommand {
    # A command belongs to the reporter when it references the reporter home path.
    param($Command, [string]$HomeFwd)
    if ($Command -isnot [string]) { return $false }
    return ((ConvertTo-FwdPath $Command).IndexOf($HomeFwd.TrimEnd('/') + '/', [StringComparison]::OrdinalIgnoreCase) -ge 0)
}

function Test-OwnedGroup {
    param($Group, [string]$HomeFwd)
    if ($null -eq $Group -or $null -eq $Group.PSObject.Properties['hooks']) { return $false }
    foreach ($h in @($Group.hooks)) {
        if ($null -ne $h -and $null -ne $h.PSObject.Properties['command'] -and (Test-OwnedCommand $h.command $HomeFwd)) { return $true }
    }
    return $false
}

function Read-Settings {
    # Returns a PSCustomObject; throws a clear message when the file exists but is not a JSON object.
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return [pscustomobject]@{} }
    $raw = [IO.File]::ReadAllText($Path, [Text.Encoding]::UTF8)
    if ([string]::IsNullOrWhiteSpace($raw)) { return [pscustomobject]@{} }
    try { $j = $raw | ConvertFrom-Json } catch { throw "$Path is not valid JSON ($($_.Exception.Message)). Nothing was changed." }
    if ($j -isnot [pscustomobject]) { throw "$Path is not a JSON object. Nothing was changed." }
    return $j
}

function Write-Settings {
    # UTF-8 without BOM, via temp file + move so a crash never leaves a half-written file.
    param([string]$Path, $Settings)
    $json = $Settings | ConvertTo-Json -Depth 20
    $tmp = $Path + '.claude-monitor.tmp'
    [IO.File]::WriteAllText($tmp, $json, (New-Object Text.UTF8Encoding $false))
    Move-Item -LiteralPath $tmp -Destination $Path -Force
}

function Set-Member {
    param($Obj, [string]$Name, $Value)
    # Assign in place when present so key order is preserved.
    if ($null -ne $Obj.PSObject.Properties[$Name]) { $Obj.$Name = $Value }
    else { Add-Member -InputObject $Obj -NotePropertyName $Name -NotePropertyValue $Value }
}

$script:SwitchTaskName = 'ClaudeMonitor switch'

function Register-SwitchTask {
    # Per-user Scheduled Task: every minute, runs switch-launch.vbs hidden. Interactive logon type,
    # so the new Claude Code window opens on the user's desktop. Replaces an existing task.
    # CLAUDE_MONITOR_SWITCH_TASK_LOG (tests) logs the call instead of touching Task Scheduler.
    param([Parameter(Mandatory)][string]$VbsPath)
    if ($env:CLAUDE_MONITOR_SWITCH_TASK_LOG) {
        Add-Content -LiteralPath $env:CLAUDE_MONITOR_SWITCH_TASK_LOG -Value ('register ' + $VbsPath)
        return
    }
    $me = [Security.Principal.WindowsIdentity]::GetCurrent().Name
    $action = New-ScheduledTaskAction -Execute 'wscript.exe' -Argument ('"' + $VbsPath + '"')
    # One repeating trigger, so the runner polls once a minute: a one-time trigger 30 s from now that
    # repeats every minute indefinitely (empty Duration). The logon trigger has no repetition: it only
    # ensures a run at logon.
    $logon = New-ScheduledTaskTrigger -AtLogOn -User $me
    $now = New-ScheduledTaskTrigger -Once -At (Get-Date).AddSeconds(30) -RepetitionInterval (New-TimeSpan -Minutes 1)
    $now.Repetition.Duration = ''
    $trigger = @($logon, $now)
    $principal = New-ScheduledTaskPrincipal -UserId $me -LogonType Interactive
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
        -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes 10)
    Register-ScheduledTask -TaskName $script:SwitchTaskName -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force | Out-Null
    # One run right away, before the one-time trigger fires.
    Start-ScheduledTask -TaskName $script:SwitchTaskName
}

function Test-RunningElevated {
    # True in a "Run as administrator" window (elevated token). A normal window of an admin account
    # is not elevated under UAC. CLAUDE_MONITOR_FAKE_ELEVATED (tests) forces the answer.
    if ($env:CLAUDE_MONITOR_FAKE_ELEVATED) { return $env:CLAUDE_MONITOR_FAKE_ELEVATED -eq '1' }
    $p = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
    return $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Test-SwitchTaskLogMode { return [bool]$env:CLAUDE_MONITOR_SWITCH_TASK_LOG }

function Unregister-SwitchTask {
    if ($env:CLAUDE_MONITOR_SWITCH_TASK_LOG) {
        Add-Content -LiteralPath $env:CLAUDE_MONITOR_SWITCH_TASK_LOG -Value 'unregister'
        return
    }
    if (Get-ScheduledTask -TaskName $script:SwitchTaskName -ErrorAction SilentlyContinue) {
        Unregister-ScheduledTask -TaskName $script:SwitchTaskName -Confirm:$false
    }
}

function Test-AccountFolder {
    # True for a folder under %USERPROFILE%\.claude-accounts (created by the switch runner).
    param([string]$Dir)
    $key = Get-ConfigDirKey $Dir
    if (-not $key) { return $false }
    $root = (Get-ConfigDirKey (Join-Path $env:USERPROFILE '.claude-accounts')) + '\'
    return $key.StartsWith($root, [StringComparison]::OrdinalIgnoreCase)
}
