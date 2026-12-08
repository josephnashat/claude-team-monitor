param(
    [string]$SupabaseUrl,
    [string]$AnonKey,
    [string]$DeviceToken,
    [string]$ConfigDir,
    [switch]$Silent,
    [switch]$SkipTestCall
)
# User-level installer: copies the reporter to its home and wires it into Claude Code's settings.json.
# No service, scheduled task or admin rights; settings.json is merged, never replaced.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'SettingsHelpers.ps1')
Import-Module (Join-Path $PSScriptRoot 'ClaudeMonitor.psm1') -Force

try {
    foreach ($p in @(
            @{ n = 'SupabaseUrl'; label = 'Supabase URL' },
            @{ n = 'AnonKey'; label = 'Supabase anon key' },
            @{ n = 'DeviceToken'; label = 'Device token (cam_...)' })) {
        if ([string]::IsNullOrWhiteSpace((Get-Variable $p.n).Value)) {
            if ($Silent) { throw "Missing -$($p.n) (required with -Silent)." }
            Set-Variable $p.n (Read-Host $p.label)
            if ([string]::IsNullOrWhiteSpace((Get-Variable $p.n).Value)) { throw "$($p.label) is required." }
        }
    }
    if ([string]::IsNullOrWhiteSpace($ConfigDir)) { $ConfigDir = Join-Path $env:USERPROFILE '.claude' }

    $reporterHome = Get-ReporterHome
    $homeFwd = ConvertTo-FwdPath $reporterHome
    $settingsPath = Join-Path $ConfigDir 'settings.json'

    # Validate settings first so an invalid file aborts before anything is touched.
    $settings = Read-Settings $settingsPath

    # 1. Copy scripts.
    New-Item -ItemType Directory -Path $reporterHome -Force | Out-Null
    if ((Resolve-Path -LiteralPath $PSScriptRoot).Path -ne (Resolve-Path -LiteralPath $reporterHome).Path) {
        foreach ($f in 'ClaudeMonitor.psm1', 'statusline.ps1', 'hook.ps1', 'send.ps1') {
            Copy-Item -LiteralPath (Join-Path $PSScriptRoot $f) -Destination (Join-Path $reporterHome $f) -Force
        }
    }

    # 2. Merge settings.json.
    New-Item -ItemType Directory -Path $ConfigDir -Force | Out-Null
    $bak = $settingsPath + '.claude-monitor.bak'
    if ((Test-Path -LiteralPath $settingsPath) -and -not (Test-Path -LiteralPath $bak)) {
        Copy-Item -LiteralPath $settingsPath -Destination $bak
    }

    $previous = $null
    $oldCmd = Get-Prop $settings @('statusLine', 'command')
    if ($oldCmd -is [string] -and $oldCmd -and -not (Test-OwnedCommand $oldCmd $homeFwd)) { $previous = $oldCmd }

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

    # 3. config.json (keep a previously saved status line on re-install).
    $cfgFile = Join-Path $reporterHome 'config.json'
    if (-not $previous -and (Test-Path -LiteralPath $cfgFile)) {
        try { $previous = Get-Prop (Get-Content -LiteralPath $cfgFile -Raw -Encoding UTF8 | ConvertFrom-Json) @('previous_statusline') } catch { }
    }
    $config = [ordered]@{
        supabase_url        = $SupabaseUrl
        anon_key            = $AnonKey
        device_token        = $DeviceToken
        config_dir          = $ConfigDir
        previous_statusline = $previous
    }
    [IO.File]::WriteAllText($cfgFile, ($config | ConvertTo-Json), (New-Object Text.UTF8Encoding $false))
    $me = [Security.Principal.WindowsIdentity]::GetCurrent().Name
    & icacls.exe $cfgFile /inheritance:r /grant:r "${me}:F" | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "icacls failed to restrict $cfgFile" }

    Write-Settings $settingsPath $settings
    Write-Host "Installed to $reporterHome; Claude Code settings updated at $settingsPath."
    if ($previous) { Write-Host "Your existing status line is kept and chained: $previous" }

    # 4. Test call (synchronous, same payload + send path as the hooks).
    if (-not $SkipTestCall) {
        try {
            $payload = New-ReportPayload -Event 'session_start' -HookInput ([pscustomobject]@{}) -Account (Get-ClaudeAccount -ConfigDir $ConfigDir) -Device (Get-DeviceContext)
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
