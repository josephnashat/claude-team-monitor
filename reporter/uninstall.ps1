param([string]$ConfigDir)
# Removes only the reporter's own settings entries, restores the previous status line, deletes the home.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'SettingsHelpers.ps1')
Import-Module (Join-Path $PSScriptRoot 'ClaudeMonitor.psm1') -Force

try {
    $reporterHome = Get-ReporterHome
    $homeFwd = ConvertTo-FwdPath $reporterHome
    $cfgFile = Join-Path $reporterHome 'config.json'
    $cfg = $null
    try { $cfg = Read-ReporterConfig } catch { }
    if ([string]::IsNullOrWhiteSpace($ConfigDir)) {
        $ConfigDir = Get-Prop $cfg @('config_dir')
        if ([string]::IsNullOrWhiteSpace($ConfigDir)) { $ConfigDir = Join-Path $env:USERPROFILE '.claude' }
    }
    $settingsPath = Join-Path $ConfigDir 'settings.json'

    if (Test-Path -LiteralPath $settingsPath) {
        $settings = Read-Settings $settingsPath
        $settingsBefore = $settings | ConvertTo-Json -Depth 20 -Compress

        $cmd = Get-Prop $settings @('statusLine', 'command')
        if (Test-OwnedCommand $cmd $homeFwd) {
            $prevObj = Get-Prop $cfg @('previous_statusline_object')
            $prevCmd = Get-Prop $cfg @('previous_statusline')
            if ($null -ne $prevObj) {
                Set-Member $settings 'statusLine' $prevObj
            } elseif ($prevCmd) {
                Set-Member $settings 'statusLine' ([pscustomobject]@{ type = 'command'; command = $prevCmd })
            } else {
                $settings.PSObject.Properties.Remove('statusLine')
                if ($null -eq $cfg) { Write-Warning 'config.json was unreadable, so any status line you had before install could not be restored.' }
            }
        }

        $hooks = Get-Prop $settings @('hooks')
        if ($hooks -is [pscustomobject]) {
            foreach ($name in @($hooks.PSObject.Properties.Name)) {
                $groups = @($hooks.$name)
                $keep = @($groups | Where-Object { -not (Test-OwnedGroup $_ $homeFwd) })
                if ($keep.Count -eq $groups.Count) { continue }
                if ($keep.Count -eq 0) { $hooks.PSObject.Properties.Remove($name) }
                else { Set-Member $hooks $name ([object[]]$keep) }
            }
            if (@($hooks.PSObject.Properties).Count -eq 0) { $settings.PSObject.Properties.Remove('hooks') }
        }
        if (($settings | ConvertTo-Json -Depth 20 -Compress) -ne $settingsBefore) {
            Write-Settings $settingsPath $settings
            Write-Host "Removed reporter entries from $settingsPath."
        }
    }

    # Only delete a directory that really is a reporter home.
    if ((Test-Path -LiteralPath $cfgFile) -or (Test-Path -LiteralPath (Join-Path $reporterHome 'ClaudeMonitor.psm1'))) {
        Remove-Module ClaudeMonitor -ErrorAction SilentlyContinue
        Set-Location $env:TEMP
        Remove-Item -LiteralPath $reporterHome -Recurse -Force
        Write-Host "Deleted $reporterHome."
    }
} catch {
    [Console]::Error.WriteLine("Uninstall failed: " + $_.Exception.Message)
    exit 1
}
exit 0
