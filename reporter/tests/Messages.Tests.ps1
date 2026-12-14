BeforeAll {
    $script:reporter = Split-Path -Parent $PSScriptRoot
    Import-Module (Join-Path $script:reporter 'Messages.psm1') -Force
    # Safety net: tests must never start a real process (the message window).
    Mock Start-Process -ModuleName Messages { throw 'tests must not start a process' }
    $script:now = [datetime]::SpecifyKind([datetime]'2026-12-10T10:00:00', 'Utc')
    $script:tricky = 'He said "hi" $x ` ' + [char]::ConvertFromUtf32(0x1F642) + ' ' + [string]::new([char[]](0x0645, 0x0631, 0x062D, 0x0628, 0x0627))
    function script:New-Msg {
        param($Id = 1, $Kind = 'task', $Text = 'Please fix the build')
        return [pscustomobject]@{ id = $Id; kind = $Kind; text = $Text; created_at = '2026-12-10T09:00:00Z'; session_id = $null; email = 'dev@example.com'; label = 'dev'; title = $null }
    }
    # Records Start calls in $script:started.
    function script:Invoke-Sync {
        param([object[]]$Messages, [bool]$Running = $false)
        $script:started = New-Object Collections.Generic.List[object]
        $run = $Running
        Sync-Messages -Messages $Messages -Now $script:now -Start { param($Id) $script:started.Add($Id) } -IsRunning { $run }.GetNewClosure()
    }
}
AfterAll { Remove-Item Env:\CLAUDE_MONITOR_HOME -ErrorAction SilentlyContinue }

Describe 'messages' {
    BeforeEach {
        $env:CLAUDE_MONITOR_HOME = Join-Path $TestDrive ('home-' + [guid]::NewGuid().ToString('N'))
        $script:dir = Get-MessageDir
    }
    It 'Get-MessageDir is state\messages under the reporter home' {
        $script:dir | Should -Be (Join-Path $env:CLAUDE_MONITOR_HOME 'state\messages')
    }
    It 'writes <id>.json and reads back quotes, dollar, backtick, emoji and Arabic exactly' {
        Invoke-Sync @((New-Msg -Id 7 -Text $script:tricky))
        Test-Path -LiteralPath (Join-Path $script:dir '7.json') | Should -BeTrue
        $bytes = [IO.File]::ReadAllBytes((Join-Path $script:dir '7.json'))
        ($bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB) | Should -BeFalse
        $m = Read-MessageFile -Id 7
        $m.text | Should -BeExactly $script:tricky
        $m.id | Should -Be 7
        $m.kind | Should -Be 'task'
        $m.email | Should -Be 'dev@example.com'
        $m.label | Should -Be 'dev'
        $m.title | Should -BeNullOrEmpty
        $m.session_id | Should -BeNullOrEmpty
        $m.created_at | Should -Be '2026-12-10T09:00:00Z'
    }
    It 'Read-MessageFile returns $null for a missing or broken file' {
        Read-MessageFile -Id 99 | Should -BeNullOrEmpty
        New-Item -ItemType Directory -Path $script:dir -Force | Out-Null
        [IO.File]::WriteAllText((Join-Path $script:dir '5.json'), '{not json', (New-Object Text.UTF8Encoding $false))
        Read-MessageFile -Id 5 | Should -BeNullOrEmpty
    }
    It 'Save-MessageLaterOnClose hides the message only for a user close (X), not for button closes' {
        Save-MessageLaterOnClose -Id 7 -Closing $true -CloseReason 'UserClosing' -Now $script:now | Should -BeFalse
        Save-MessageLaterOnClose -Id 7 -Closing $false -CloseReason 'FormOwnerClosing' -Now $script:now | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $script:dir '7.later') | Should -BeFalse
        Save-MessageLaterOnClose -Id 7 -Closing $false -CloseReason 'UserClosing' -Now $script:now | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $script:dir '7.later') | Should -BeTrue
    }
    It 'removes the files (and the later file) of a message no longer in the list, and keeps others' {
        Invoke-Sync @((New-Msg -Id 1), (New-Msg -Id 2))
        Save-MessageLater -Id 1 -Now $script:now
        Invoke-Sync @((New-Msg -Id 2))
        Test-Path -LiteralPath (Join-Path $script:dir '1.json') | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $script:dir '1.later') | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $script:dir '2.json') | Should -BeTrue
    }
    It 'removes every message file when the list becomes empty, and leaves window.pid alone' {
        Invoke-Sync @((New-Msg -Id 1))
        [IO.File]::WriteAllText((Join-Path $script:dir 'window.pid'), '{}')
        Invoke-Sync @()
        @(Get-ChildItem -LiteralPath $script:dir -File | ForEach-Object Name) | Should -Be @('window.pid')
        $script:started.Count | Should -Be 0
    }
    It 'Remove-MessageFiles deletes json and later' {
        Invoke-Sync @((New-Msg -Id 3))
        Save-MessageLater -Id 3 -Now $script:now
        Remove-MessageFiles -Id 3
        @(Get-ChildItem -LiteralPath $script:dir -File) | Should -BeNullOrEmpty
    }
    It 'writes nothing and does not throw for an invalid entry: <name>' -ForEach @(
        @{ name = 'id not a number'; id = 'abc'; kind = 'task'; text = 'hi' }
        @{ name = 'unknown kind'; id = 1; kind = 'x'; text = 'hi' }
        @{ name = 'text not a string'; id = 1; kind = 'task'; text = 42 }
        @{ name = 'null text'; id = 1; kind = 'task'; text = $null }
    ) {
        { Invoke-Sync @((New-Msg -Id $id -Kind $kind -Text $text)) } | Should -Not -Throw
        Test-Path -LiteralPath $script:dir | Should -BeFalse
        $script:started.Count | Should -Be 0
    }
    It 'never throws when the folder cannot be written' {
        New-Item -ItemType Directory -Path (Split-Path -Parent $script:dir) -Force | Out-Null
        [IO.File]::WriteAllText($script:dir, 'a file where the folder should be')
        { Invoke-Sync @((New-Msg)) } | Should -Not -Throw
    }
    It 'starts the window once with the oldest id when nothing is running' {
        Invoke-Sync @((New-Msg -Id 4), (New-Msg -Id 9))
        ($script:started -join ',') | Should -Be '4'
    }
    It 'does not start a window when one is running' {
        Invoke-Sync @((New-Msg -Id 4)) -Running $true
        $script:started.Count | Should -Be 0
        Test-Path -LiteralPath (Join-Path $script:dir '4.json') | Should -BeTrue
    }
    It 'skips a message pressed Later 10 minutes ago and starts the next one' {
        Invoke-Sync @((New-Msg -Id 4), (New-Msg -Id 9))
        Save-MessageLater -Id 4 -Now $script:now.AddMinutes(-10)
        Invoke-Sync @((New-Msg -Id 4), (New-Msg -Id 9))
        ($script:started -join ',') | Should -Be '9'
        Invoke-Sync @((New-Msg -Id 4))
        $script:started.Count | Should -Be 0
    }
    It 'starts a message pressed Later 31 minutes ago' {
        Invoke-Sync @((New-Msg -Id 4))
        Save-MessageLater -Id 4 -Now $script:now.AddMinutes(-31)
        Invoke-Sync @((New-Msg -Id 4))
        ($script:started -join ',') | Should -Be '4'
    }
    It 'with an empty list and no files, starts nothing and writes nothing' {
        Invoke-Sync @()
        $script:started.Count | Should -Be 0
        Test-Path -LiteralPath $script:dir | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $env:CLAUDE_MONITOR_HOME 'state') | Should -BeFalse
    }
    It 'does not log message text' {
        Invoke-Sync @((New-Msg -Id 4 -Text 'secret plan alpha'))
        $log = Join-Path $env:CLAUDE_MONITOR_HOME 'reporter.log'
        if (Test-Path -LiteralPath $log) { (Get-Content -LiteralPath $log -Raw) | Should -Not -Match 'secret plan' }
    }

    Context 'window.pid' {
        BeforeEach {
            $script:created = [datetime]::SpecifyKind([datetime]'2026-12-10T09:30:00', 'Utc')
            $script:table = @{ 321 = $script:created }
            $script:lookup = { param($ProcId) $c = $script:table[[int]$ProcId]; if ($c) { [pscustomobject]@{ Name = 'powershell.exe'; ParentProcessId = 1; CreationDate = $c } } }
        }
        It 'is not running without a window.pid' {
            Test-MessageWindowRunning -GetProcess $script:lookup | Should -BeFalse
        }
        It 'Save-MessageWindowPid then Test-MessageWindowRunning is true for the same process' {
            Save-MessageWindowPid -ProcId 321 -GetProcess $script:lookup
            $j = [IO.File]::ReadAllText((Join-Path $script:dir 'window.pid')) | ConvertFrom-Json
            $j.pid | Should -Be 321
            Test-MessageWindowRunning -GetProcess $script:lookup | Should -BeTrue
        }
        It 'is false when the process is gone, or the PID was reused (different start time)' {
            Save-MessageWindowPid -ProcId 321 -GetProcess $script:lookup
            $script:table = @{}
            Test-MessageWindowRunning -GetProcess $script:lookup | Should -BeFalse
            $script:table = @{ 321 = $script:created.AddMinutes(5) }
            Test-MessageWindowRunning -GetProcess $script:lookup | Should -BeFalse
        }
        It 'is true for the real current process and false after Remove-MessageWindowPid' {
            Save-MessageWindowPid
            Test-MessageWindowRunning | Should -BeTrue
            Remove-MessageWindowPid
            Test-MessageWindowRunning | Should -BeFalse
        }
        It 'a running window (real pid) stops Sync-Messages from starting another' {
            Save-MessageWindowPid
            $script:started = New-Object Collections.Generic.List[object]
            Sync-Messages -Messages @((New-Msg -Id 4)) -Now $script:now -Start { param($Id) $script:started.Add($Id) }
            $script:started.Count | Should -Be 0
        }
    }
}

Describe 'message replies' {
    BeforeEach {
        $env:CLAUDE_MONITOR_HOME = Join-Path $TestDrive ('home-' + [guid]::NewGuid().ToString('N'))
        $script:dir = Get-MessageDir
        Invoke-Sync @((New-Msg -Id 5))
        $script:calls = New-Object Collections.Generic.List[object]
    }
    function script:New-Call { param([string]$Answer) $ans = $Answer; $list = $script:calls; return { param($Rpc, $Body) $list.Add(@{ rpc = $Rpc; body = $Body }); $ans }.GetNewClosure() }
    It 'posts message_reply with the exact reply text and p_done false' {
        $reply = 'yes "ok" $x ' + [char]::ConvertFromUtf32(0x1F642)
        Send-MessageReply -Id 5 -Reply $reply -Done $false -Call (New-Call 'ok') | Should -Be 'ok'
        $script:calls[0].rpc | Should -Be 'message_reply'
        $script:calls[0].body.p_id | Should -Be 5
        $script:calls[0].body.p_reply | Should -BeExactly $reply
        $script:calls[0].body.p_done | Should -BeFalse
    }
    It 'removes the files on ok and on closed, keeps them on an error' {
        Send-MessageReply -Id 5 -Reply 'x' -Done $false -Call (New-Call 'bad_token') | Should -Be 'error'
        Test-Path (Join-Path $script:dir '5.json') | Should -BeTrue
        Send-MessageReply -Id 5 -Reply 'x' -Done $false -Call { throw 'net' } | Should -Be 'error'
        Test-Path (Join-Path $script:dir '5.json') | Should -BeTrue
        Send-MessageReply -Id 5 -Reply 'x' -Done $false -Call (New-Call 'bad_reply') | Should -Be 'bad_reply'
        Test-Path (Join-Path $script:dir '5.json') | Should -BeTrue
        Send-MessageReply -Id 5 -Reply 'x' -Done $false -Call (New-Call 'closed') | Should -Be 'closed'
        Test-Path (Join-Path $script:dir '5.json') | Should -BeFalse
        Invoke-Sync @((New-Msg -Id 5))
        Send-MessageReply -Id 5 -Reply 'x' -Done $true -Call (New-Call 'ok') | Should -Be 'ok'
        Test-Path (Join-Path $script:dir '5.json') | Should -BeFalse
    }
    It 'sends p_reply null for Done without a reply' {
        Send-MessageReply -Id 5 -Reply '' -Done $true -Call (New-Call 'ok') | Should -Be 'ok'
        $script:calls[0].body.p_reply | Should -BeNullOrEmpty
        $script:calls[0].body.p_done | Should -BeTrue
        ($script:calls[0].body | ConvertTo-Json -Compress) | Should -Match '"p_reply":null'
    }
    It 'Send-MessageSeen calls message_seen and returns the server text or error' {
        Send-MessageSeen -Id 5 -Call (New-Call 'ok') | Should -Be 'ok'
        $script:calls[0].rpc | Should -Be 'message_seen'
        Send-MessageSeen -Id 5 -Call { throw 'net' } | Should -Be 'error'
    }
    It 'never logs the reply text' {
        Send-MessageReply -Id 5 -Reply 'secret-reply-text' -Done $false -Call (New-Call 'ok') | Out-Null
        $log = Join-Path $env:CLAUDE_MONITOR_HOME 'reporter.log'
        if (Test-Path $log) { (Get-Content -Raw $log) | Should -Not -Match 'secret-reply-text' }
    }
    It 'labels the kinds' {
        Get-MessageKindLabel -Kind 'task' | Should -Be 'Task'
        Get-MessageKindLabel -Kind 'switch' | Should -Be 'Switch account'
        Get-MessageKindLabel -Kind 'note' | Should -Be 'Note'
        Get-MessageKindLabel -Kind 'notify' | Should -Be 'Message'
    }
}

Describe 'messages from other PCs and the conversation' {
    BeforeAll {
        $script:me = 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee'
        $script:hany = '11111111-2222-3333-4444-555555555555'
        $script:osama = '99999999-8888-7777-6666-555555555555'
        function script:New-Hist {
            param($Id, [bool]$Mine = $false, $From = $null, $FromId = $null, $To = 'Me', $ToId = $script:me, $Kind = 'task', $Text = 't', $Reply = $null)
            [pscustomobject]@{ id = $Id; at = '2026-12-10T08:00:00Z'; mine = $Mine; from = $From; from_id = $FromId; to = $To; to_id = $ToId; kind = $Kind; text = $Text; reply = $Reply; replied_at = $null }
        }
        $script:hist = @(
            (New-Hist 1 -Text 'from joe'),
            (New-Hist 2 -Mine $true -From 'Me' -FromId $script:me -To 'Hany' -ToId $script:hany -Kind 'notify' -Text 'to hany' -Reply 'hany says ok'),
            (New-Hist 3 -From 'Hany' -FromId $script:hany -Kind 'note' -Text 'hany says ok'),
            (New-Hist 4 -From 'Osama' -FromId $script:osama -Kind 'notify' -Text 'from osama'),
            (New-Hist 5 -From 'Hany' -FromId $script:hany -Kind 'notify' -Text 'from hany'),
            (New-Hist 6 -Mine $true -From 'Me' -FromId $script:me -To 'Osama' -ToId $script:osama -Kind 'notify' -Text 'to osama'))
    }
    BeforeEach {
        $env:CLAUDE_MONITOR_HOME = Join-Path $TestDrive ('home-' + [guid]::NewGuid().ToString('N'))
        $script:dir = Get-MessageDir
    }
    It 'accepts kind notify and keeps from / from_id' {
        $m = [pscustomobject]@{ id = 8; kind = 'notify'; text = 'build done'; created_at = '2026-12-10T09:00:00Z'; from = 'Hany'; from_id = $script:hany }
        Invoke-Sync @($m)
        $r = Read-MessageFile -Id 8
        $r.kind | Should -Be 'notify'
        $r.from | Should -Be 'Hany'
        $r.from_id | Should -Be $script:hany
        ($script:started -join ',') | Should -Be '8'
    }
    It 'treats a sender without a valid id as Joe' {
        $m = [pscustomobject]@{ id = 8; kind = 'task'; text = 'x'; from = 'Hany'; from_id = 'not-a-guid' }
        Invoke-Sync @($m)
        $r = Read-MessageFile -Id 8
        $r.from | Should -BeNullOrEmpty
        Get-MessageHeader $r | Should -Be 'Message from Joe'
    }
    It 'headers: Joe, a PC message, and a reply coming back from a PC (OK only)' {
        Get-MessageHeader ([ordered]@{ kind = 'task'; from = $null }) | Should -Be 'Message from Joe'
        Get-MessageHeader ([ordered]@{ kind = 'notify'; from = 'Hany' }) | Should -Be 'Message from Hany'
        Get-MessageHeader ([ordered]@{ kind = 'note'; from = 'Hany' }) | Should -Be 'Reply from Hany'
        Test-MessageAcknowledgeOnly ([ordered]@{ kind = 'note'; from = 'Hany' }) | Should -BeTrue
        Test-MessageAcknowledgeOnly ([ordered]@{ kind = 'note'; from = $null }) | Should -BeFalse
        Test-MessageAcknowledgeOnly ([ordered]@{ kind = 'notify'; from = 'Hany' }) | Should -BeFalse
    }
    It 'Joe''s thread holds only Joe''s earlier messages' {
        $t = @(Get-MessageThread -Message ([ordered]@{ id = 50; from_id = $null }) -History $script:hist)
        @($t | ForEach-Object { $_.id }) | Should -Be @(1)
    }
    It 'a PC thread holds what that PC sent here and what this PC sent there, oldest first, a reply shown once' {
        $t = @(Get-MessageThread -Message ([ordered]@{ id = 50; from_id = $script:hany }) -History $script:hist)
        @($t | ForEach-Object { $_.id }) | Should -Be @(2, 5)
        $t = @(Get-MessageThread -Message ([ordered]@{ id = 50; from_id = $script:osama }) -History $script:hist)
        @($t | ForEach-Object { $_.id }) | Should -Be @(4, 6)
    }
    It 'leaves the message itself out, and an empty history gives nothing' {
        @(Get-MessageThread -Message ([ordered]@{ id = 5; from_id = $script:hany }) -History $script:hist | ForEach-Object { $_.id }) | Should -Be @(2)
        @(Get-MessageThread -Message ([ordered]@{ id = 5; from_id = $script:hany }) -History @()).Count | Should -Be 0
        Format-MessageThread -Items @() | Should -Be ''
    }
    It 'formats who, text and the reply as plain text' {
        $txt = Format-MessageThread -Items @($script:hist[1], $script:hist[4])
        $lines = $txt -split "`r`n"
        $lines[0] | Should -Match '^You to Hany - .+:$'
        $lines[1] | Should -Be 'to hany'
        $lines[2] | Should -Match '^  > Hany replied: hany says ok$'
        $lines[4] | Should -Match '^Hany - .+:$'
        $lines[5] | Should -Be 'from hany'
        (Format-MessageThread -Items @($script:hist[0])) | Should -Match '^Joe - '
        $mine = New-Hist 9 -Text 'q' -Reply 'my answer'
        (Format-MessageThread -Items @($mine)) | Should -Match '  > You replied: my answer$'
    }
    It 'writes history.json with the open messages, only when it changed, and removes it with them' {
        $m = [pscustomobject]@{ id = 8; kind = 'notify'; text = 'x'; from = 'Hany'; from_id = $script:hany }
        $script:started = New-Object Collections.Generic.List[object]
        Sync-Messages -Messages @($m) -History $script:hist -Now $script:now -Start { } -IsRunning { $true }
        $file = Join-Path $script:dir 'history.json'
        @(Read-MessageHistory).Count | Should -Be 6
        (Read-MessageHistory)[1].reply | Should -Be 'hany says ok'
        $old = [datetime]'2020-01-01'
        (Get-Item $file).LastWriteTime = $old
        Sync-Messages -Messages @($m) -History $script:hist -Now $script:now -Start { } -IsRunning { $true }
        (Get-Item $file).LastWriteTime | Should -Be $old
        Sync-Messages -Messages @($m) -History @($script:hist[0]) -Now $script:now -Start { } -IsRunning { $true }
        @(Read-MessageHistory).Count | Should -Be 1
        Sync-Messages -Messages @() -Now $script:now -Start { } -IsRunning { $true }
        Test-Path $file | Should -BeFalse
    }
    It 'shows line breaks of any kind as Windows line breaks' {
        $txt = Format-MessageThread -Items @((New-Hist 1 -Text "a`nb" -Reply "c`nd"))
        $txt.Contains("a`r`nb") | Should -BeTrue
        $txt.Contains("c`r`nd") | Should -BeTrue
    }
    It 'message-window.ps1 parses (the window itself is never opened in tests)' {
        $errors = $null
        [void][Management.Automation.Language.Parser]::ParseFile((Join-Path $script:reporter 'message-window.ps1'), [ref]$null, [ref]$errors)
        @($errors).Count | Should -Be 0
    }
    It 'drops broken history items' {
        $m = [pscustomobject]@{ id = 8; kind = 'task'; text = 'x' }
        Sync-Messages -Messages @($m) -History @([pscustomobject]@{ id = 'x'; text = 'a' }, [pscustomobject]@{ id = 3; text = 42 }, (New-Hist 4 -Text 'fine')) -Now $script:now -Start { } -IsRunning { $true }
        @(Read-MessageHistory | ForEach-Object { $_.id }) | Should -Be @(4)
    }
}
