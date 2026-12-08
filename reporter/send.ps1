param([Parameter(Mandatory)][string]$File)
# Detached sender: POST one queued payload to the report() RPC, then delete it. Exits quickly.
try {
    Import-Module (Join-Path $PSScriptRoot 'ClaudeMonitor.psm1') -Force
    try {
        $cfg = Read-ReporterConfig
        if (-not $cfg) { throw 'config.json missing' }
        $payload = [IO.File]::ReadAllText($File, [Text.Encoding]::UTF8) | ConvertFrom-Json
        $r = Invoke-ReportCall -Config $cfg -Payload $payload
        if ([string]$r -ne 'ok') { Write-ReporterLog ("send: server returned " + [string]$r) }
    } catch {
        Write-ReporterLog ("send failed: " + $_.Exception.Message)
    } finally {
        Remove-Item -LiteralPath $File -Force -ErrorAction SilentlyContinue
        Get-ChildItem -LiteralPath (Split-Path -Parent $File) -Filter *.json -ErrorAction SilentlyContinue |
            Where-Object { $_.LastWriteTime -lt (Get-Date).AddHours(-1) } |
            Remove-Item -Force -ErrorAction SilentlyContinue
        # Session state (throttle + remembered account) of sessions quiet for a week.
        Get-ChildItem -LiteralPath (Join-Path (Get-ReporterHome) 'state') -Filter *.json -ErrorAction SilentlyContinue |
            Where-Object { $_.LastWriteTime -lt (Get-Date).AddDays(-7) } |
            Remove-Item -Force -ErrorAction SilentlyContinue
    }
} catch { }
exit 0
