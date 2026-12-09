Set-StrictMode -Version Latest
# Approved self-update: the reporter installs only a version Joe published in the dashboard
# (next_switch's "update":{"version","sha256"}). The download URL is never taken from the server:
# it is built from the fixed repository below and the validated version. Nothing downloaded runs
# unless its SHA-256 equals the published one and it declares that version; never a lower or equal one.

Import-Module (Join-Path $PSScriptRoot 'ClaudeMonitor.psm1')

$script:RepoZipBase = 'https://github.com/josephnashat/claude-team-monitor/archive/refs/tags/reporter-v'
$script:VersionPattern = '^[0-9]{1,9}\.[0-9]{1,9}\.[0-9]{1,9}\z'
$script:Sha256Pattern = '^[0-9a-fA-F]{64}\z'
$script:RetryMinutes = 60
$script:InstallTimeoutMs = 300000

function Test-ReleaseVersion {
    param($Version)
    return ($Version -is [string] -and $Version -cmatch $script:VersionPattern)
}

function Compare-ReleaseVersion {
    # -1, 0 or 1, comparing x.y.z part by part as numbers.
    param([Parameter(Mandatory)][string]$A, [Parameter(Mandatory)][string]$B)
    $pa = $A.Split('.'); $pb = $B.Split('.')
    for ($i = 0; $i -lt 3; $i++) {
        $x = [long]$pa[$i]; $y = [long]$pb[$i]
        if ($x -gt $y) { return 1 }
        if ($x -lt $y) { return -1 }
    }
    return 0
}

function Get-ReleaseUrl {
    param([Parameter(Mandatory)][string]$Version)
    if (-not (Test-ReleaseVersion $Version)) { throw 'bad version' }
    return ($script:RepoZipBase + $Version + '.zip')
}

function Get-DeclaredVersion {
    # The version a ClaudeMonitor.psm1 declares on its own `$script:ReporterVersion = 'x.y.z'` line,
    # or $null.
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
    $text = [IO.File]::ReadAllText($Path, [Text.Encoding]::UTF8)
    $m = [regex]::Match($text, "(?m)^\`$script:ReporterVersion = '([0-9]{1,9}\.[0-9]{1,9}\.[0-9]{1,9})'\r?$")
    if (-not $m.Success) { return $null }
    return $m.Groups[1].Value
}

function Find-ExtractedReporter {
    # The reporter folder of an extracted tag archive: <Root>\<one top folder>\reporter holding
    # ClaudeMonitor.psm1. $null when there is none or more than one.
    param([Parameter(Mandatory)][string]$Root)
    if (-not (Test-Path -LiteralPath $Root -PathType Container)) { return $null }
    $found = @(Get-ChildItem -LiteralPath $Root -Directory | ForEach-Object { Join-Path $_.FullName 'reporter' } |
        Where-Object { Test-Path -LiteralPath (Join-Path $_ 'ClaudeMonitor.psm1') -PathType Leaf })
    if ($found.Count -ne 1) { return $null }
    return [string]$found[0]
}

function Get-FileSha256 {
    param([Parameter(Mandatory)][string]$Path)
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

function ConvertTo-NativeArgument {
    # One double-quoted Windows command-line argument (paths hold no double quote; backslashes
    # before the closing quote are doubled).
    param([Parameter(Mandatory)][string]$Value)
    return ('"' + ($Value -replace '(\\+)\z', '$1$1') + '"')
}

function New-InstallArguments {
    # powershell.exe arguments running install.ps1 in silent update mode for one config folder.
    param([Parameter(Mandatory)][string]$Script, [string]$ConfigDir)
    $a = '-NoProfile -ExecutionPolicy Bypass -File ' + (ConvertTo-NativeArgument $Script) + ' -Silent -SkipTestCall'
    if ($ConfigDir) { $a += ' -ConfigDir ' + (ConvertTo-NativeArgument $ConfigDir) }
    return $a
}

function Invoke-InstallScript {
    # Runs install.ps1 hidden and waits for it; returns its exit code (-1 after a timeout).
    param([Parameter(Mandatory)][string]$Script, [string]$ConfigDir)
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $psi.Arguments = New-InstallArguments -Script $Script -ConfigDir $ConfigDir
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $p = [Diagnostics.Process]::Start($psi)
    if (-not $p.WaitForExit($script:InstallTimeoutMs)) {
        try { $p.Kill() } catch { }
        return -1
    }
    return $p.ExitCode
}

function Save-WebFile {
    param([Parameter(Mandatory)][string]$Url, [Parameter(Mandatory)][string]$Path)
    # Windows PowerShell 5.1 may default to TLS 1.0/1.1, which GitHub refuses.
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    $ProgressPreference = 'SilentlyContinue'
    Invoke-WebRequest -Uri $Url -OutFile $Path -UseBasicParsing -TimeoutSec 120
}

function Expand-ReleaseZip {
    param([Parameter(Mandatory)][string]$Zip, [Parameter(Mandatory)][string]$Dest)
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    [IO.Compression.ZipFile]::ExtractToDirectory($Zip, $Dest)
}

function Get-UpdateStateFile { return (Join-Path (Get-ReporterHome) 'state\update.json') }

function Test-UpdateRecentlyFailed {
    # True when the last recorded attempt was for Version, failed, and is under an hour old.
    param([Parameter(Mandatory)][string]$Version, [Parameter(Mandatory)][datetime]$Now)
    $file = Get-UpdateStateFile
    if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { return $false }
    try {
        $j = Get-Content -LiteralPath $file -Raw -ErrorAction Stop | ConvertFrom-Json
        if ([string](Get-Prop $j @('version')) -cne $Version -or [string](Get-Prop $j @('status')) -cne 'failed') { return $false }
        $at = [datetime]::Parse([string](Get-Prop $j @('at')), $null, [Globalization.DateTimeStyles]::RoundtripKind)
        return (($Now.ToUniversalTime() - $at.ToUniversalTime()).TotalMinutes -lt $script:RetryMinutes)
    } catch { return $false }
}

function Save-UpdateAttempt {
    param([string]$Version, [string]$Status, [string]$Reason, [datetime]$Now)
    $file = Get-UpdateStateFile
    try {
        New-Item -ItemType Directory -Path (Split-Path -Parent $file) -Force | Out-Null
        $j = [ordered]@{ version = $Version; status = $Status; reason = $(if ($Reason) { $Reason } else { $null }); at = $Now.ToUniversalTime().ToString('o') }
        [IO.File]::WriteAllText($file, ($j | ConvertTo-Json -Compress), (New-Object Text.UTF8Encoding $false))
    } catch { }
}

function Install-Release {
    # Download, fingerprint check, extraction, version check and install.ps1 per folder in Work.
    # Returns $null on success, else the failure reason.
    param([string]$Version, [string]$Sha256, [string]$Work, [string[]]$Folders,
        [scriptblock]$Download, [scriptblock]$Hash, [scriptblock]$Extract, [scriptblock]$RunInstall)
    $zip = Join-Path $Work 'release.zip'
    try { & $Download (Get-ReleaseUrl $Version) $zip } catch { return 'download_failed' }
    if (-not (Test-Path -LiteralPath $zip -PathType Leaf)) { return 'download_failed' }
    $actual = $null
    try { $actual = [string](& $Hash $zip) } catch { }
    if (-not $actual -or $actual -cnotmatch $script:Sha256Pattern -or $actual -ine $Sha256) { return 'hash_mismatch' }
    $dest = Join-Path $Work 'x'
    try { & $Extract $zip $dest } catch { return 'install_failed' }
    $reporter = Find-ExtractedReporter $dest
    if (-not $reporter -or (Get-DeclaredVersion (Join-Path $reporter 'ClaudeMonitor.psm1')) -cne $Version) { return 'version_mismatch' }
    $script = Join-Path $reporter 'install.ps1'
    if (-not (Test-Path -LiteralPath $script -PathType Leaf)) { return 'install_failed' }
    # Without known folders install.ps1 picks the single installed (or the default) folder itself.
    $dirs = if (@($Folders).Count -gt 0) { @($Folders) } else { @($null) }
    foreach ($d in $dirs) {
        $code = $null
        try { $code = & $RunInstall $script $d } catch { }
        if ($code -ne 0) { return 'install_failed' }
    }
    return $null
}

function Invoke-ReporterUpdate {
    # Installs the offered version when it is valid and newer than this reporter, then reports the
    # result with update_result. A failed version is not tried again for an hour. Logs carry the
    # version and the result only. Never throws.
    param(
        $Offer,
        [scriptblock]$Download = { param($Url, $Path) Save-WebFile -Url $Url -Path $Path },
        [scriptblock]$Hash = { param($Path) Get-FileSha256 -Path $Path },
        [scriptblock]$Extract = { param($Zip, $Dest) Expand-ReleaseZip -Zip $Zip -Dest $Dest },
        [scriptblock]$RunInstall = { param($Script, $ConfigDir) Invoke-InstallScript -Script $Script -ConfigDir $ConfigDir },
        [scriptblock]$Call = { param($Rpc, $Body) Invoke-RpcCall -Config (Read-ReporterConfig) -Rpc $Rpc -Body $Body -TimeoutSec 15 },
        [string[]]$Folders,
        [datetime]$Now = (Get-Date)
    )
    try {
        if ($null -eq $Offer) { return }
        $version = Get-Prop $Offer @('version')
        $sha = Get-Prop $Offer @('sha256')
        if (-not (Test-ReleaseVersion $version)) { return }
        if ($sha -isnot [string] -or $sha -cnotmatch $script:Sha256Pattern) { return }
        if ((Compare-ReleaseVersion $version (Get-ReporterVersion)) -le 0) { return }
        if (Test-UpdateRecentlyFailed -Version $version -Now $Now) { return }

        $root = Join-Path (Get-ReporterHome) 'update'
        $reason = 'install_failed'
        try {
            # One update at a time (the scheduled task ignores a new run while one is running):
            # whatever an interrupted attempt left here is removed first.
            if (Test-Path -LiteralPath $root) { Remove-Item -LiteralPath $root -Recurse -Force }
            $work = Join-Path $root ([guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path $work -Force | Out-Null
            $reason = Install-Release -Version $version -Sha256 $sha -Work $work -Folders $Folders `
                -Download $Download -Hash $Hash -Extract $Extract -RunInstall $RunInstall
        } catch {
            $reason = 'install_failed'
        } finally {
            try { if (Test-Path -LiteralPath $root) { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction Stop } } catch { }
        }

        $status = if ($reason) { 'failed' } else { 'ok' }
        Save-UpdateAttempt -Version $version -Status $status -Reason $reason -Now $Now
        $answer = $null
        try { $answer = & $Call 'update_result' @{ p_version = $version; p_status = $status; p_reason = $(if ($reason) { $reason } else { $null }) } }
        catch { $answer = 'error ' + $_.Exception.GetType().Name }
        try { Write-ReporterLog ('update {0}: {1}{2} -> {3}' -f $version, $status, $(if ($reason) { " ($reason)" } else { '' }), [string]$answer) } catch { }
    } catch {
        try { Write-ReporterLog ('update error: ' + $_.Exception.GetType().Name) } catch { }
    }
}

Export-ModuleMember -Function Test-ReleaseVersion, Compare-ReleaseVersion, Get-ReleaseUrl, Get-DeclaredVersion, Find-ExtractedReporter, Get-FileSha256, New-InstallArguments, Invoke-ReporterUpdate
