param([Parameter(Mandatory)][string]$File)
# Detached sender: POST one queued payload to the report() RPC, then delete it. Exits quickly.
try {
    Import-Module (Join-Path $PSScriptRoot 'ClaudeMonitor.psm1') -Force
    try {
        $cfg = Read-ReporterConfig
        if (-not $cfg) { throw 'config.json missing' }
        $payload = [IO.File]::ReadAllText($File, [Text.Encoding]::UTF8) | ConvertFrom-Json
        $body = @{ p_token = $cfg.device_token; p_payload = $payload } | ConvertTo-Json -Depth 8 -Compress
        $headers = @{ apikey = $cfg.anon_key; Authorization = 'Bearer ' + $cfg.anon_key }
        $uri = ([string]$cfg.supabase_url).TrimEnd('/') + '/rest/v1/rpc/report'
        $r = Invoke-RestMethod -Uri $uri -Method Post -Headers $headers -TimeoutSec 5 `
            -ContentType 'application/json; charset=utf-8' -Body ([Text.Encoding]::UTF8.GetBytes($body))
        if ([string]$r -ne 'ok') { Write-ReporterLog ("send: server returned " + [string]$r) }
    } catch {
        Write-ReporterLog ("send failed: " + $_.Exception.Message)
    } finally {
        Remove-Item -LiteralPath $File -Force -ErrorAction SilentlyContinue
        Get-ChildItem -LiteralPath (Split-Path -Parent $File) -Filter *.json -ErrorAction SilentlyContinue |
            Where-Object { $_.LastWriteTime -lt (Get-Date).AddHours(-1) } |
            Remove-Item -Force -ErrorAction SilentlyContinue
    }
} catch { }
exit 0
