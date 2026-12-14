# Claude Team Monitor: one-paste install. Used from the dashboard as
#   irm https://josephnashat.github.io/claude-team-monitor/install.ps1 | iex; Install-ClaudeMonitor -Code K7Q-29F-XM4
# With -Code: trades the one-time install code for this PC's device token. Without -Code:
# reinstalls with the settings already saved on this PC. Either way it downloads the published
# reporter, checks its SHA-256 against the published one, and runs the reporter's install.ps1.
# The Supabase URL and anon key below are public (they are in the dashboard too).

function Install-ClaudeMonitor {
    [CmdletBinding()]
    param([string]$Code)

    $ErrorActionPreference = 'Stop'
    $url = 'https://szwftczsxchifrkkymnc.supabase.co'
    $anon = 'eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpc3MiOiJzdXBhYmFzZSIsInJlZiI6InN6d2Z0Y3pzeGNoaWZya2t5bW5jIiwicm9sZSI6ImFub24iLCJpYXQiOjE3OTY4MTk4MzksImV4cCI6MjExMjM5NTgzOX0.YcoK5V7UNA7aB1YWxd1y7P1SQq3mxz3D-kZhdoif23c'
    $repoZip = 'https://github.com/josephnashat/claude-team-monitor/archive/refs/tags/reporter-v'
    try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch { }

    $principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
    if ($principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        Write-Host 'Please use a normal PowerShell window, not "Run as administrator". Nothing was changed.' -ForegroundColor Red
        return
    }

    $headers = @{ apikey = $anon; Authorization = "Bearer $anon"; 'Content-Type' = 'application/json' }
    $token = $null
    if ($Code) {
        Write-Host 'Checking the install code...'
        $body = @{ p_code = $Code } | ConvertTo-Json -Compress
        $r = Invoke-RestMethod -Method Post -Uri "$url/rest/v1/rpc/redeem_install_code" -Headers $headers -Body $body -TimeoutSec 30
        if ($r.error -eq 'paused') { Write-Host 'Too many wrong codes were tried in the last hour. Wait an hour, then make a new code on the dashboard.' -ForegroundColor Red; return }
        if ($r.error -or -not $r.token) { Write-Host 'That install code is wrong, already used or expired (codes last 30 minutes). Make a new one on the dashboard: Setup, Add a PC.' -ForegroundColor Red; return }
        $token = $r.token
        $version = $r.version
        $sha = $r.sha256
        Write-Host "Code accepted for PC $($r.name)."
    } else {
        $cfg = Join-Path $env:LOCALAPPDATA 'ClaudeMonitor\config.json'
        if (-not (Test-Path -LiteralPath $cfg)) {
            Write-Host 'This PC has no saved settings yet. Use the line with -Code from the dashboard (Setup, Add a PC).' -ForegroundColor Red
            return
        }
        $rel = Invoke-RestMethod -Uri "$url/rest/v1/reporter_release?select=version,sha256&id=eq.1" -Headers $headers -TimeoutSec 30
        $version = @($rel)[0].version
        $sha = @($rel)[0].sha256
    }
    if (-not $version -or $sha -notmatch '^[0-9a-fA-F]{64}$') { Write-Host 'No published reporter version was found. Ask Joe.' -ForegroundColor Red; return }

    $work = Join-Path ([IO.Path]::GetTempPath()) ('claude-monitor-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $work | Out-Null
    try {
        $zip = Join-Path $work 'reporter.zip'
        Write-Host "Downloading reporter $version..."
        Invoke-WebRequest -Uri ($repoZip + $version + '.zip') -OutFile $zip -UseBasicParsing -TimeoutSec 120
        $got = (Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($got -ne $sha.ToLowerInvariant()) { Write-Host 'The download does not match the published fingerprint (SHA-256). Nothing was installed.' -ForegroundColor Red; return }
        Expand-Archive -LiteralPath $zip -DestinationPath (Join-Path $work 'x')
        $installer = Get-ChildItem -LiteralPath (Join-Path $work 'x') -Directory | ForEach-Object { Join-Path $_.FullName 'reporter\install.ps1' } |
            Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
        if (-not $installer) { Write-Host 'The download has no reporter installer. Ask Joe.' -ForegroundColor Red; return }

        $args2 = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $installer)
        if ($token) { $args2 += @('-SupabaseUrl', $url, '-AnonKey', $anon, '-DeviceToken', $token) }
        & powershell.exe @args2
        if ($LASTEXITCODE -ne 0) { Write-Host "The installer stopped with code $LASTEXITCODE." -ForegroundColor Red }
    } finally {
        Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
    }
}
