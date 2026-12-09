# Scheduled Task entry (every minute, hidden): run this PC's account switch requests.
# Never throws; logs results only (request id, status, reason), never titles, emails or paths.
try {
    Import-Module (Join-Path $PSScriptRoot 'ClaudeMonitor.psm1') -Force
    Import-Module (Join-Path $PSScriptRoot 'Switch.psm1') -Force
    if (Read-ReporterConfig) { Invoke-SwitchPoll }
} catch {
    try { Write-ReporterLog ('switch error: ' + $_.Exception.GetType().Name) } catch { }
}
exit 0
