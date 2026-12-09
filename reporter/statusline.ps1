# Claude Code status line: print a line, queue a report when due. Never throws.
$dot = [string][char]0x00B7
$text = $null
$stdinRaw = $null
try {
    Import-Module (Join-Path $PSScriptRoot 'ClaudeMonitor.psm1') -Force
    [Console]::InputEncoding = [Text.Encoding]::UTF8
    $stdinRaw = [Console]::In.ReadToEnd()
    $in = try { $stdinRaw | ConvertFrom-Json } catch { $null }
    if ($null -eq $in) { $in = [pscustomobject]@{} }
    $cfg = Read-ReporterConfig
    $cfgDir = Resolve-ClaudeConfigDir $cfg
    $acct = Get-ClaudeAccount -ConfigDir $cfgDir
    $payload = New-ReportPayload -Event 'status' -HookInput $in -Account $acct -Device (Get-DeviceContext)

    $prev = Get-PreviousStatusline $cfg $cfgDir
    if ($prev) {
        $tmp = Join-Path ([IO.Path]::GetTempPath()) ('cm-' + [guid]::NewGuid().ToString('N') + '.json')
        try {
            [IO.File]::WriteAllText($tmp, [string]$stdinRaw, (New-Object Text.UTF8Encoding $false))
            $psi = New-Object Diagnostics.ProcessStartInfo
            $psi.FileName = 'cmd.exe'
            $psi.Arguments = '/s /c "' + $prev + ' < "' + $tmp + '""'
            $psi.UseShellExecute = $false
            $psi.CreateNoWindow = $true
            $psi.RedirectStandardOutput = $true
            $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
            $proc = [Diagnostics.Process]::Start($psi)
            $task = $proc.StandardOutput.ReadToEndAsync()
            if ($proc.WaitForExit(2000)) { $text = $task.Result.Trim() } else { try { $proc.Kill() } catch { } }
        } catch {
            Write-ReporterLog ("previous statusline error: " + $_.Exception.Message)
        } finally {
            Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
        }
    }

    if (-not $text -and -not $prev) {
        $parts = @()
        if ($acct -and $acct.email) { $parts += ([string]$acct.email -split '@')[0] }
        $wk = $payload.limits.seven_day.pct
        $fh = $payload.limits.five_hour.pct
        if ($null -ne $wk) { $parts += ('week {0}%' -f [math]::Round($wk)) }
        if ($null -ne $fh) { $parts += ('5h {0}%' -f [math]::Round($fh)) }
        $text = $parts -join " $dot "
    }

    $sid = [string]$payload.session.id
    if ($sid) {
        # An account switch is about to replace this window: tell the developer.
        $notice = Get-SessionNotice -SessionId $sid -ConfigDir $cfgDir
        if ($notice) { $text = $notice }
    }
    if ($cfg -and $sid -and (Test-ShouldSend -SessionId $sid -Payload $payload)) {
        Add-ReportToOutbox -Payload $payload
    }
} catch {
    try { Write-ReporterLog ("statusline error: " + $_.Exception.Message) } catch { }
}
if (-not $text) { $text = 'Claude monitor' }
try {
    $bytes = (New-Object Text.UTF8Encoding $false).GetBytes($text + "`n")
    $o = [Console]::OpenStandardOutput()
    $o.Write($bytes, 0, $bytes.Length)
    $o.Flush()
} catch { }
exit 0
