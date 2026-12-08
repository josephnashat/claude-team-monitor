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
