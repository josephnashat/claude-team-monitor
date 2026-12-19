param(
    [Parameter(Mandatory)][AllowEmptyString()][string]$Message,
    [string]$Condition,
    [string]$To
)
# /notify-<pc>: sends the developer's message through the notify() RPC, synchronously. With -To
# (a PC id) it goes to that PC (pop-up there + its linked Telegram chat; to this PC: Telegram
# only); without it, to the owner (Telegram + dashboard), as before 1.4.0.
# Prints exactly one line; exit 0 when sent, 1 otherwise.
# The message and condition are never written to reporter.log (only the result is).
$result = $null

function Get-TooLongReason {
    # The server would cut an over-long text silently, so refuse it here instead. Counted in
    # Unicode code points after trimming, as the server counts (an emoji is one character).
    param([string]$Text, [string]$Cond)
    $count = { param($s) @($s.Trim().ToCharArray() | Where-Object { -not [char]::IsLowSurrogate($_) }).Count }
    if ((& $count $Text) -gt 500) { return 'message too long (max 500 characters)' }
    if ($Cond -and (& $count $Cond) -gt 200) { return 'condition too long (max 200 characters)' }
    return $null
}

try {
    Import-Module (Join-Path $PSScriptRoot 'ClaudeMonitor.psm1') -Force
    $result = Get-TooLongReason $Message $Condition
    if (-not $result) {
        try {
            if ([string]::IsNullOrWhiteSpace($Message)) { throw 'empty message' }
            $cfg = Read-ReporterConfig
            if (-not $cfg) { throw 'reporter is not installed (config.json missing)' }
            $acct = Get-ClaudeAccount -ConfigDir (Resolve-ClaudeConfigDir $cfg)
            $projectDir = if ($env:CLAUDE_PROJECT_DIR) { $env:CLAUDE_PROJECT_DIR } else { (Get-Location).ProviderPath }
            $project = $null
            try { $project = [IO.Path]::GetFileName(([string]$projectDir).TrimEnd([char]92, '/')) } catch { }
            if ([string]::IsNullOrEmpty($project)) { $project = $null }
            $email = Get-Prop $acct @('email')
            $payload = [ordered]@{
                account   = $(if ($email) { [ordered]@{ email = [string]$email } } else { $null })
                project   = $project
                text      = $Message
                condition = $(if ([string]::IsNullOrEmpty($Condition)) { $null } else { $Condition })
            }
            if (-not [string]::IsNullOrWhiteSpace($To)) { $payload['to'] = $To.Trim() }
            $body = [ordered]@{ p_token = [string]$cfg.device_token; p_payload = $payload } | ConvertTo-Json -Depth 6 -Compress
            # Windows PowerShell 5.1 may default to TLS 1.0/1.1, which Supabase refuses.
            [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
            $headers = @{ apikey = [string]$cfg.anon_key; Authorization = 'Bearer ' + [string]$cfg.anon_key }
            $uri = ([string]$cfg.supabase_url).TrimEnd('/') + '/rest/v1/rpc/notify'
            # UTF-8 bytes, so quotes, $, backticks and non-ASCII text arrive exactly as written.
            $result = [string](Invoke-RestMethod -Uri $uri -Method Post -Headers $headers -TimeoutSec 10 `
                    -ContentType 'application/json; charset=utf-8' -Body ([Text.Encoding]::UTF8.GetBytes($body)))
        } catch {
            $result = 'error: ' + $_.Exception.Message
        }
    }
    Write-ReporterLog ('notify: ' + $result)
} catch {
    if (-not $result) { $result = 'error: ' + $_.Exception.Message }
}
$result = ([string]$result -replace '\s+', ' ').Trim()
if ($result -eq 'ok') {
    Write-Output 'Notification sent.'
    exit 0
}
if ($result -eq 'ok_no_chat') {
    Write-Output 'Notification sent as a pop-up on that PC (no Telegram chat is linked to it).'
    exit 0
}
if ($result -eq 'no_chat') {
    Write-Output 'Notification not sent: no Telegram chat is linked to this PC.'
    exit 1
}
Write-Output ('Notification not sent: ' + $result)
exit 1
