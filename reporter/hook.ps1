param([Parameter(Mandatory)][ValidateSet('session_start', 'prompt', 'stop', 'stop_failure', 'session_end')][string]$Event)
# Claude Code hook: queue a payload. Never throws, never prints.
try {
    Import-Module (Join-Path $PSScriptRoot 'ClaudeMonitor.psm1') -Force
    $in = Read-StdinJson
    $cfg = Read-ReporterConfig
    if ($cfg) {
        # Candidate property paths holding the reason / failure type, first non-empty wins.
        $paths = switch ($Event) {
            'session_end'  { , @('reason') }
            'stop_failure' { @(, @('reason')) + @(, @('error_type')) + @(, @('error', 'type')) }
            default        { @() }
        }
        $reason = $null
        foreach ($path in $paths) {
            $v = $in
            foreach ($k in $path) {
                $prop = if ($null -ne $v) { $v.PSObject.Properties[$k] } else { $null }
                $v = if ($prop) { $prop.Value } else { $null }
            }
            if ($v) { $reason = [string]$v; break }
        }
        $acct = Get-ClaudeAccount -ConfigDir (Resolve-ClaudeConfigDir $cfg)
        $sid = [string](Get-Prop $in @('session_id'))
        if ($sid) {
            if ($acct -and $acct.email) { Save-SessionAccount -SessionId $sid -Account $acct }
            elseif ($Event -eq 'session_end') {
                # /logout clears oauthAccount before SessionEnd fires: use the session's last account.
                $acct = Get-SessionAccount -SessionId $sid
            }
        }
        if ($sid -and ($Event -eq 'session_start' -or ($Event -eq 'prompt' -and -not (Get-SessionProcess -SessionId $sid)))) {
            # Remember which Claude Code process owns this session (for the account switch).
            $proc = Find-ClaudeProcess
            if ($proc) { Save-SessionProcess -SessionId $sid -Process $proc }
        }
        $payload = New-ReportPayload -Event $Event -HookInput $in -Account $acct -Device (Get-DeviceContext) -Reason $reason
        Add-ReportToOutbox -Payload $payload
        if ($Event -in 'stop', 'stop_failure' -and $sid) {
            # The first turn after a prompt reopened this session ends with Stop or, when the API
            # call fails, StopFailure: send Claude's answer (the first one clears the marker).
            # Only the error type is logged: a message could quote transcript text.
            try { Add-PromptAnswerToOutbox -SessionId $sid -TranscriptPath ([string](Get-Prop $in @('transcript_path'))) }
            catch { Write-ReporterLog ("hook: prompt answer failed: " + $_.Exception.GetType().Name) }
        }
    }
} catch {
    Write-ReporterLog ("hook error: " + $_.Exception.Message)
}
exit 0
