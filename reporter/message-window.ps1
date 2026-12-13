param([Parameter(Mandatory)][long]$Id)
# The window for one message from Joe. Started by the poll (Sync-Messages) only while a message is
# open; it exits when the message is answered, hidden with Later or cancelled. A thin UI over the
# Messages.psm1 / Switch.psm1 functions. Network use: one message_seen when shown and one
# message_reply per Send/Done click; the 5-second timer only checks the local file. Message and
# reply text are never logged. Nothing here runs claude, except Prepare switch (claude auth status).
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
Import-Module (Join-Path $PSScriptRoot 'ClaudeMonitor.psm1')
Import-Module (Join-Path $PSScriptRoot 'Messages.psm1')
Import-Module (Join-Path $PSScriptRoot 'Switch.psm1')

$msg = Read-MessageFile -Id $Id
if ($null -eq $msg) { exit 0 }

Save-MessageWindowPid
try {
    try {
        Add-Type -AssemblyName System.Windows.Forms
        Add-Type -AssemblyName System.Drawing
        [Windows.Forms.Application]::EnableVisualStyles()
        # The poll starts this script with -WindowStyle Hidden; Windows applies that to the first
        # window the process shows, so the form must show itself again explicitly (see Add_Shown).
        Add-Type -Namespace ClaudeMonitorUi -Name Native -MemberDefinition '[DllImport("user32.dll")] public static extern bool ShowWindow(System.IntPtr hWnd, int nCmdShow);'
    } catch {
        # No UI available: hide this message for 30 minutes instead of restarting every minute.
        try { Save-MessageLater -Id $Id -Now ([datetime]::UtcNow) } catch { }
        throw
    }

    $isSwitch = ($msg.kind -ceq 'switch' -and $msg.session_id -and $msg.email -and $msg.label)
    $height = if ($isSwitch) { 700 } else { 480 }
    $form = New-Object Windows.Forms.Form
    $form.Text = 'Message from Joe'
    $form.ClientSize = New-Object Drawing.Size(460, $height)
    $form.StartPosition = 'CenterScreen'
    $form.TopMost = $true
    $form.ShowInTaskbar = $true
    $form.FormBorderStyle = 'FixedDialog'
    $form.MaximizeBox = $false
    $form.MinimizeBox = $true
    $form.Font = New-Object Drawing.Font('Segoe UI', 9)

    function New-Label {
        param([string]$Text, [int]$Y, [int]$H = 20, [bool]$Bold = $false)
        $l = New-Object Windows.Forms.Label
        $l.Text = $Text
        $l.Location = New-Object Drawing.Point(12, $Y)
        $l.Size = New-Object Drawing.Size(436, $H)
        if ($Bold) { $l.Font = New-Object Drawing.Font($form.Font, [Drawing.FontStyle]::Bold) }
        $form.Controls.Add($l)
        return $l
    }

    $when = ''
    if ($msg.created_at) {
        try { $when = ' - ' + [datetime]::Parse([string]$msg.created_at, $null, [Globalization.DateTimeStyles]::RoundtripKind).ToLocalTime().ToString('yyyy-MM-dd HH:mm') } catch { $when = '' }
    }
    $null = New-Label -Text ((Get-MessageKindLabel -Kind $msg.kind) + $when) -Y 10 -Bold $true

    $body = New-Object Windows.Forms.TextBox
    $body.Multiline = $true
    $body.ReadOnly = $true
    $body.ScrollBars = 'Vertical'
    $body.Location = New-Object Drawing.Point(12, 34)
    $body.Size = New-Object Drawing.Size(436, 130)
    $body.Text = [string]$msg.text
    $form.Controls.Add($body)

    $y = 172
    $status = $null
    $btnPrepare = $null
    if ($isSwitch) {
        $steps = @(
            '1. In the old Claude Code window type /exit.',
            '2. Click Prepare switch.',
            '3. Open a new terminal, paste (Ctrl+V) and press Enter.',
            '4. If Claude asks you to sign in, use its normal sign-in screen.'
        )
        foreach ($t in $steps) { $null = New-Label -Text $t -Y $y; $y += 20 }
        $btnPrepare = New-Object Windows.Forms.Button
        $btnPrepare.Text = 'Prepare switch'
        $btnPrepare.Location = New-Object Drawing.Point(12, ($y + 4))
        $btnPrepare.Size = New-Object Drawing.Size(130, 28)
        $form.Controls.Add($btnPrepare)
        $y += 38
    }

    # Quick replies: one click sends a ready-made answer (the window then closes like Send reply).
    # Narrow label: a full-width label sits on top of the buttons and hides their text.
    $quickLabel = New-Label -Text 'Quick reply:' -Y ($y + 6)
    $quickLabel.Width = 76
    $quick = @()
    $x = 90
    foreach ($q in @('On it', 'Need help', "Can't now")) {
        $qb = New-Object Windows.Forms.Button
        $qb.Text = $q
        $qb.Location = New-Object Drawing.Point($x, $y)
        $qb.Size = New-Object Drawing.Size(110, 28)
        $form.Controls.Add($qb)
        $quick += $qb
        $x += 118
    }
    $y += 40

    $null = New-Label -Text 'Your reply (optional):' -Y $y
    $y += 22
    $reply = New-Object Windows.Forms.TextBox
    $reply.Multiline = $true
    $reply.MaxLength = 1000
    $reply.ScrollBars = 'Vertical'
    $reply.AcceptsReturn = $true
    $reply.Location = New-Object Drawing.Point(12, $y)
    $reply.Size = New-Object Drawing.Size(436, 90)
    $form.Controls.Add($reply)
    $y += 98

    $null = New-Label -Text 'Never type a password or sign-in code here.' -Y $y
    $y += 24
    $status = New-Label -Text '' -Y $y -H 36
    $status.ForeColor = [Drawing.Color]::DarkBlue
    $y += 40

    $btnSend = New-Object Windows.Forms.Button
    $btnSend.Text = 'Send reply'
    $btnSend.Location = New-Object Drawing.Point(12, $y)
    $btnSend.Size = New-Object Drawing.Size(110, 30)
    $btnSend.Enabled = $false
    $form.Controls.Add($btnSend)
    $btnDone = New-Object Windows.Forms.Button
    $btnDone.Text = 'Done'
    $btnDone.Location = New-Object Drawing.Point(130, $y)
    $btnDone.Size = New-Object Drawing.Size(110, 30)
    $form.Controls.Add($btnDone)
    $btnLater = New-Object Windows.Forms.Button
    $btnLater.Text = 'Later'
    $btnLater.Location = New-Object Drawing.Point(338, $y)
    $btnLater.Size = New-Object Drawing.Size(110, 30)
    $form.Controls.Add($btnLater)

    $state = @{ closing = $false }
    # Shows a final line, then closes the window after 5 seconds.
    $closeSoon = {
        param([string]$Text)
        $state.closing = $true
        $status.Text = $Text
        $btnSend.Enabled = $false; $btnDone.Enabled = $false; $btnLater.Enabled = $false
        foreach ($qb in $quick) { $qb.Enabled = $false }
        if ($btnPrepare) { $btnPrepare.Enabled = $false }
        $t = New-Object Windows.Forms.Timer
        $t.Interval = 5000
        $t.Add_Tick({ $t.Stop(); $form.Close() }.GetNewClosure())
        $t.Start()
    }.GetNewClosure()

    $reply.Add_TextChanged({ $btnSend.Enabled = (-not $state.closing) -and ($reply.Text.Trim().Length -gt 0) }.GetNewClosure())

    $submit = {
        param([bool]$Done, [string]$Text)
        if ($state.closing) { return }
        $form.Cursor = [Windows.Forms.Cursors]::WaitCursor
        $btnSend.Enabled = $false; $btnDone.Enabled = $false
        foreach ($qb in $quick) { $qb.Enabled = $false }
        try { $r = Send-MessageReply -Id $Id -Reply $Text -Done $Done } catch { $r = 'error' }
        $form.Cursor = [Windows.Forms.Cursors]::Default
        if ($r -eq 'ok') { $state.closing = $true; $form.Close(); return }
        if ($r -eq 'closed') { & $closeSoon 'Joe closed this message.'; return }
        $status.Text = 'Not sent - try again.'
        $btnDone.Enabled = $true
        foreach ($qb in $quick) { $qb.Enabled = $true }
        $btnSend.Enabled = ($reply.Text.Trim().Length -gt 0)
    }.GetNewClosure()
    $btnSend.Add_Click({ & $submit $false $reply.Text }.GetNewClosure())
    $btnDone.Add_Click({ & $submit $true $reply.Text }.GetNewClosure())
    foreach ($qb in $quick) {
        $qText = $qb.Text
        $qb.Add_Click({ & $submit $false $qText }.GetNewClosure())
    }

    $btnLater.Add_Click({
        try { Save-MessageLater -Id $Id -Now ([datetime]::UtcNow) } catch { }
        $state.closing = $true
        $form.Close()
    }.GetNewClosure())

    if ($btnPrepare) {
        $btnPrepare.Add_Click({
            $form.Cursor = [Windows.Forms.Cursors]::WaitCursor
            $btnPrepare.Enabled = $false
            try { $r = Invoke-PrepareSwitch -SessionId ([string]$msg.session_id) -Email ([string]$msg.email) -Label ([string]$msg.label) }
            catch { $r = @{ ok = $false; reason = 'error' } }
            $form.Cursor = [Windows.Forms.Cursors]::Default
            $btnPrepare.Enabled = $true
            if ($r.ok) {
                try { Set-Clipboard -Value ([string]$r.command); $status.Text = 'Ready: the command is copied.' }
                catch { $status.Text = 'Could not prepare the switch. Tell Joe.' }
            } elseif ($r.reason -eq 'still_open') {
                $status.Text = 'Close the old session first (/exit), then click again.'
            } else {
                $status.Text = 'Could not prepare the switch. Tell Joe.'
            }
        }.GetNewClosure())
    }

    # Joe cancelled the message: the poll deleted the local file. Local check only, no network.
    $watch = New-Object Windows.Forms.Timer
    $watch.Interval = 5000
    $watch.Add_Tick({
        if ($state.closing) { return }
        if (-not (Test-Path -LiteralPath (Join-Path (Get-MessageDir) ('{0}.json' -f $Id)) -PathType Leaf)) {
            $watch.Stop()
            & $closeSoon 'Joe cancelled this message.'
        }
    }.GetNewClosure())
    $watch.Start()

    # X behaves like Later (buttons set $state.closing first, so they are not affected).
    $form.Add_FormClosing({
        param($s, $e)
        $null = Save-MessageLaterOnClose -Id $Id -Closing ([bool]$state.closing) -CloseReason ([string]$e.CloseReason) -Now ([datetime]::UtcNow)
    }.GetNewClosure())

    $form.Add_Shown({
        # SW_SHOWNOACTIVATE (4): visible and on top (TopMost) without taking the keyboard focus.
        try { $null = [ClaudeMonitorUi.Native]::ShowWindow($form.Handle, 4) } catch { }
        Show-SwitchToast -Title 'Message from Joe' -Body 'A message window is open on your screen.'
        try { $null = Send-MessageSeen -Id $Id } catch { }
    }.GetNewClosure())

    [void]$form.ShowDialog()
} finally {
    Remove-MessageWindowPid
}
