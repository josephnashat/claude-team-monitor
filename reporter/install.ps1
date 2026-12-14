param(
    [string]$SupabaseUrl,
    [string]$AnonKey,
    [string]$DeviceToken,
    [string]$ConfigDir,
    [switch]$Silent,
    [switch]$SkipTestCall,
    [switch]$SkipSwitchTask,
    [switch]$AllowAdmin
)
# User-level installer: copies the reporter to its home and wires it into Claude Code's settings.json.
# No service or admin rights (one per-user scheduled task runs the account-switch runner); settings.json is merged, never replaced.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'SettingsHelpers.ps1')
Import-Module (Join-Path $PSScriptRoot 'ClaudeMonitor.psm1') -Force

try {
    # Run as administrator, the files and the scheduled task end up owned by the administrator and a
    # later normal update cannot replace them (Access denied). -AllowAdmin overrides, for special cases.
    if (-not $AllowAdmin -and (Test-RunningElevated)) {
        throw 'Do not run the install as administrator. Close this window, open a normal PowerShell (not "Run as administrator") and run the same command again. Nothing was changed.'
    }

    # Update mode: a re-run on a computer that already has the reporter reuses the values saved in
    # config.json for every parameter left out. Explicit values win per field.
    $cfgFile = Join-Path (Get-ReporterHome) 'config.json'
    $saved = $null
    $savedUnreadable = $false
    if (Test-Path -LiteralPath $cfgFile) {
        try { $saved = Get-Content -LiteralPath $cfgFile -Raw -Encoding UTF8 | ConvertFrom-Json } catch { $saved = $null }
        if ($saved -isnot [pscustomobject]) { $saved = $null; $savedUnreadable = $true }
    }

    $fields = @(
        @{ n = 'SupabaseUrl'; key = 'supabase_url'; label = 'Supabase URL'; said = 'Supabase URL' },
        @{ n = 'AnonKey'; key = 'anon_key'; label = 'Supabase anon key'; said = 'anon key' },
        @{ n = 'DeviceToken'; key = 'device_token'; label = 'Device token (cam_...)'; said = 'device token' })
    $reused = @()
    foreach ($p in $fields) {
        if ([string]::IsNullOrWhiteSpace((Get-Variable $p.n).Value)) {
            $v = Get-Prop $saved @($p.key)
            if ($v -is [string] -and -not [string]::IsNullOrWhiteSpace($v)) {
                Set-Variable $p.n $v
                $reused += $p.said
            }
        }
    }
    if ($reused.Count -gt 0) {
        $list = if ($reused.Count -eq 1) { $reused[0] } else { ($reused[0..($reused.Count - 2)] -join ', ') + ' and ' + $reused[-1] }
        Write-Host "Update mode: reusing saved $list from $cfgFile"   # never the token itself
    }

    foreach ($p in $fields) {
        if ([string]::IsNullOrWhiteSpace((Get-Variable $p.n).Value)) {
            if ($Silent) {
                $why = if ($savedUnreadable) { " The saved $cfgFile exists but could not be read." } else { '' }
                throw "Missing -$($p.n) (required with -Silent).$why"
            }
            if ($p.n -eq 'DeviceToken') {
                # Secret: do not echo it.
                $sec = Read-Host $p.label -AsSecureString
                Set-Variable $p.n ([Net.NetworkCredential]::new('', $sec).Password)
            } else {
                Set-Variable $p.n (Read-Host $p.label)
            }
            if ([string]::IsNullOrWhiteSpace((Get-Variable $p.n).Value)) { throw "$($p.label) is required." }
        }
    }

    $savedDirs = Get-ConfigDirEntries $saved
    if ([string]::IsNullOrWhiteSpace($ConfigDir)) {
        $known = @($savedDirs.Values | ForEach-Object { $_.config_dir } | Where-Object { $_ -and -not (Test-AccountFolder $_) })
        if ($known.Count -gt 1) {
            throw ("The reporter is installed in several Claude config folders on this computer: " + ($known -join '; ') +
                '. Run the command again with -ConfigDir "<folder>" for each folder you want to update. Nothing was changed.')
        }
        $ConfigDir = if ($known.Count -eq 1) { [string]$known[0] } else { Join-Path $env:USERPROFILE '.claude' }
    }

    $reporterHome = Get-ReporterHome
    $homeFwd = ConvertTo-FwdPath $reporterHome
    $settingsPath = Join-Path $ConfigDir 'settings.json'

    # Validate settings first so an invalid file aborts before anything is touched.
    $settings = Read-Settings $settingsPath
    $settingsBefore = $settings | ConvertTo-Json -Depth 20 -Compress
    $template = Join-Path $PSScriptRoot 'commands\notify-pc.template.md'
    if (-not (Test-Path -LiteralPath $template -PathType Leaf)) { throw "Missing $template. Nothing was changed." }

    # 1. Copy scripts.
    New-Item -ItemType Directory -Path $reporterHome -Force | Out-Null
    if ((Resolve-Path -LiteralPath $PSScriptRoot).Path -ne (Resolve-Path -LiteralPath $reporterHome).Path) {
        foreach ($f in 'ClaudeMonitor.psm1', 'statusline.ps1', 'hook.ps1', 'send.ps1', 'notify.ps1', 'uninstall.ps1', 'SettingsHelpers.ps1', 'switch.ps1', 'switch-launch.vbs', 'Switch.psm1', 'Messages.psm1', 'message-window.ps1', 'Update.psm1') {
            Copy-Item -LiteralPath (Join-Path $PSScriptRoot $f) -Destination (Join-Path $reporterHome $f) -Force
        }
        # The template the background check builds the /notify-<pc> commands from.
        New-Item -ItemType Directory -Path (Join-Path $reporterHome 'commands') -Force | Out-Null
        Copy-Item -LiteralPath $template -Destination (Join-Path $reporterHome 'commands\notify-pc.template.md') -Force
    }

    # 2. Merge settings.json.
    New-Item -ItemType Directory -Path $ConfigDir -Force | Out-Null
    $bak = $settingsPath + '.claude-monitor.bak'
    if ((Test-Path -LiteralPath $settingsPath) -and -not (Test-Path -LiteralPath $bak)) {
        Copy-Item -LiteralPath $settingsPath -Destination $bak
    }

    $previous = $null
    $previousObj = $null
    $oldSl = Get-Prop $settings @('statusLine')
    $oldCmd = Get-Prop $oldSl @('command')
    if ($null -ne $oldSl -and -not (Test-OwnedCommand $oldCmd $homeFwd)) {
        $previousObj = $oldSl   # whole object, restored verbatim on uninstall
        if ($oldCmd -is [string] -and $oldCmd) { $previous = $oldCmd }
    }

    $statusCmd = 'powershell -NoProfile -ExecutionPolicy Bypass -File "' + $homeFwd + '/statusline.ps1"'
    Set-Member $settings 'statusLine' ([pscustomobject]@{ type = 'command'; command = $statusCmd; refreshInterval = 300 })

    if ($null -eq $settings.PSObject.Properties['hooks'] -or $settings.hooks -isnot [pscustomobject]) {
        Set-Member $settings 'hooks' ([pscustomobject]@{})
    }
    foreach ($name in $script:HookEvents.Keys) {
        $keep = @()
        if ($null -ne $settings.hooks.PSObject.Properties[$name]) {
            $keep = @(@($settings.hooks.$name) | Where-Object { -not (Test-OwnedGroup $_ $homeFwd) })
        }
        $cmd = 'powershell -NoProfile -ExecutionPolicy Bypass -File "' + $homeFwd + '/hook.ps1" -Event ' + $script:HookEvents[$name]
        $group = [pscustomobject]@{ hooks = @([pscustomobject]@{ type = 'command'; command = $cmd; timeout = 10 }) }
        Set-Member $settings.hooks $name ([object[]]($keep + $group))
    }

    # 3. config.json. Each Claude config folder keeps its own previous status line, so installing
    # into a second folder does not clobber the first; re-install keeps the saved one.
    $dirs = $savedDirs
    $key = Get-ConfigDirKey $ConfigDir
    if ($null -eq $previousObj -and $dirs.Contains($key)) {
        $previous = $dirs[$key].previous_statusline
        $previousObj = $dirs[$key].previous_statusline_object
    }
    $dirs[$key] = [pscustomobject]@{ config_dir = $ConfigDir; previous_statusline = $previous; previous_statusline_object = $previousObj }
    $config = [ordered]@{
        supabase_url = $SupabaseUrl
        anon_key     = $AnonKey
        device_token = $DeviceToken
        config_dir   = $ConfigDir
        config_dirs  = $dirs
    }
    # Restrict the ACL while the file is still empty, so the token is never readable by others.
    if (-not (Test-Path -LiteralPath $cfgFile)) { [IO.File]::WriteAllBytes($cfgFile, [byte[]]@()) }
    $me = [Security.Principal.WindowsIdentity]::GetCurrent().Name
    & icacls.exe $cfgFile /inheritance:r /grant:r "${me}:F" | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "icacls failed to restrict $cfgFile" }
    [IO.File]::WriteAllText($cfgFile, ($config | ConvertTo-Json -Depth 10), (New-Object Text.UTF8Encoding $false))

    # 4. The /notify-<pc> commands are written by the background check (next_switch lists the PCs);
    # a notify-joe.md left by an older version is replaced there, not here.

    if (-not (Test-Path -LiteralPath $settingsPath) -or (($settings | ConvertTo-Json -Depth 20 -Compress) -ne $settingsBefore)) {
        Write-Settings $settingsPath $settings
    }
    Write-Host "Installed to $reporterHome; Claude Code settings updated at $settingsPath."
    if ($previous) { Write-Host "Your existing status line is kept and chained: $previous" }

    # 5. The per-user task that runs the switch runner every minute (replaces an existing one).
    # A failure here does not abort the install: the reporter works without it, only switching does not.
    if (-not $SkipSwitchTask) {
        try {
            Register-SwitchTask (Join-Path $reporterHome 'switch-launch.vbs')
            if (Test-SwitchTaskLogMode) { Write-Host 'Scheduled task skipped (test log mode).' }
            else { Write-Host 'Registered and started the scheduled task "ClaudeMonitor switch".' }
        } catch {
            Write-Host "Warning: could not create the switch task (switching will not work on this PC): $($_.Exception.Message)"
        }
    }

    # 6. Test call (synchronous, same payload + send path as the hooks).
    if (-not $SkipTestCall) {
        try {
            $payload = New-ReportPayload -Event 'session_start' -HookInput ([pscustomobject]@{ session_id = ('install-test-' + [guid]::NewGuid().ToString('N')); cwd = $reporterHome }) -Account (Get-ClaudeAccount -ConfigDir $ConfigDir) -Device (Get-DeviceContext)
            $r = Invoke-ReportCall -Config ([pscustomobject]$config) -Payload $payload
            Write-Host "Test call result: $r"
        } catch {
            Write-Warning "Test call failed: $($_.Exception.Message)"
        }
    }
} catch {
    [Console]::Error.WriteLine("Install failed: " + $_.Exception.Message)
    exit 1
}
exit 0
