param([Parameter(Mandatory)][string]$File)
# Detached sender: POST one queued payload to its RPC (report, or prompt_answer for a prompt
# answer), then delete it. Exits quickly. The log never carries the answer text.
try {
    Import-Module (Join-Path $PSScriptRoot 'ClaudeMonitor.psm1') -Force
    $rpc = 'report'
    try {
        $cfg = Read-ReporterConfig
        if (-not $cfg) { throw 'config.json missing' }
        $payload = [IO.File]::ReadAllText($File, [Text.Encoding]::UTF8) | ConvertFrom-Json
        if ([string](Get-Prop $payload @('rpc')) -eq 'prompt_answer') { $rpc = 'prompt_answer' }
        $r = Send-OutboxPayload -Config $cfg -Payload $payload
        if ([string]$r -ne 'ok') { Write-ReporterLog ("send {0}: server returned {1}" -f $rpc, [string]$r) }
    } catch {
        Write-ReporterLog ("send {0} failed: {1}" -f $rpc, $_.Exception.Message)
    } finally {
        Remove-Item -LiteralPath $File -Force -ErrorAction SilentlyContinue
        Get-ChildItem -LiteralPath (Split-Path -Parent $File) -Filter *.json -ErrorAction SilentlyContinue |
            Where-Object { $_.LastWriteTime -lt (Get-Date).AddHours(-1) } |
            Remove-Item -Force -ErrorAction SilentlyContinue
        # Session state (throttle + remembered account) of sessions quiet for a week.
        Get-ChildItem -LiteralPath (Join-Path (Get-ReporterHome) 'state') -Filter *.json -ErrorAction SilentlyContinue |
            Where-Object { $_.LastWriteTime -lt (Get-Date).AddDays(-7) } |
            Remove-Item -Force -ErrorAction SilentlyContinue
        # Restart the background check if it stopped (local file check; at most every 10 minutes).
        $null = Invoke-SwitchTaskRepair
    }
} catch { }
exit 0
