BeforeAll {
    $script:reporter = Split-Path -Parent $PSScriptRoot
    Import-Module (Join-Path $script:reporter 'ClaudeMonitor.psm1') -Force
    $script:savedEnv = @{ CLAUDE_CONFIG_DIR = $env:CLAUDE_CONFIG_DIR; CLAUDE_PROJECT_DIR = $env:CLAUDE_PROJECT_DIR }
    Remove-Item Env:\CLAUDE_CONFIG_DIR, Env:\CLAUDE_PROJECT_DIR -ErrorAction SilentlyContinue

    $script:opened = [datetime]::Parse('2026-12-10T10:00:00Z', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]'AdjustToUniversal,AssumeUniversal')

    # One transcript line in the shape Claude Code writes (one content block per assistant line;
    # the blocks of one API message share message.id). Content is made up.
    function script:New-Line {
        param([string]$Type, [int]$Minute, [string]$MsgId, $Content, [switch]$Sidechain)
        $ts = $script:opened.AddMinutes($Minute).ToString('yyyy-MM-ddTHH:mm:ss.fffZ')
        $e = [ordered]@{ parentUuid = $null; isSidechain = [bool]$Sidechain; type = $Type; uuid = [guid]::NewGuid().ToString(); timestamp = $ts; sessionId = 's1' }
        if ($Type -eq 'assistant') {
            $e.message = [ordered]@{ model = 'm'; id = $MsgId; type = 'message'; role = 'assistant'; content = @($Content); stop_reason = 'end_turn' }
        } elseif ($Type -eq 'user') {
            $e.message = [ordered]@{ role = 'user'; content = $Content }
        }
        return ($e | ConvertTo-Json -Depth 8 -Compress)
    }
    function script:Text([string]$t) { [ordered]@{ type = 'text'; text = $t } }
    function script:Thinking { [ordered]@{ type = 'thinking'; thinking = 'THINKING-TEXT'; signature = 'x' } }
    function script:ToolUse { [ordered]@{ type = 'tool_use'; id = 'toolu_1'; name = 'Bash'; input = @{ command = 'dir' } } }

    function script:Write-Transcript {
        param([string[]]$Lines)
        $f = Join-Path $TestDrive ('t-' + [guid]::NewGuid().ToString('N') + '.jsonl')
        [IO.File]::WriteAllText($f, (($Lines -join "`n") + "`n"), (New-Object Text.UTF8Encoding $false))
        return $f
    }

    # A typical answered turn: older history before the window opened, then the prompt turn.
    function script:New-AnsweredTranscript {
        Write-Transcript @(
            (New-Line 'user' -5 $null 'OLD-QUESTION'),
            (New-Line 'assistant' -4 'msg_old' (Text 'OLD-ANSWER')),
            '{"type":"queue-operation","operation":"enqueue","sessionId":"s1"}',
            (New-Line 'user' 1 $null 'NEW-QUESTION'),
            (New-Line 'assistant' 2 'msg_a' (Thinking)),
            (New-Line 'assistant' 2 'msg_a' (Text 'Looking.')),
            (New-Line 'assistant' 2 'msg_a' (ToolUse)),
            (New-Line 'user' 3 $null @([ordered]@{ type = 'tool_result'; tool_use_id = 'toolu_1'; content = 'TOOL-OUTPUT' })),
            (New-Line 'assistant' 4 'msg_b' (Thinking)),
            (New-Line 'assistant' 4 'msg_b' (Text 'FINAL-PART-1')),
            (New-Line 'assistant' 4 'msg_b' (Text 'FINAL-PART-2')),
            '{"type":"system","subtype":"stop_hook_summary","sessionId":"s1"}',
            '{"type":"last-prompt","lastPrompt":"x","sessionId":"s1"}'
        )
    }

    function script:Invoke-Script {
        param([string]$Script, [string[]]$Arguments = @(), [string]$Stdin = '')
        $psi = New-Object Diagnostics.ProcessStartInfo
        $psi.FileName = 'powershell.exe'
        $psi.Arguments = ('-NoProfile -ExecutionPolicy Bypass -File "{0}" {1}' -f (Join-Path $script:reporter $Script), ($Arguments -join ' '))
        $psi.UseShellExecute = $false
        $psi.RedirectStandardInput = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
        $psi.EnvironmentVariables['CLAUDE_MONITOR_NO_SPAWN'] = '1'
        foreach ($k in 'CLAUDE_CONFIG_DIR', 'CLAUDE_PROJECT_DIR') { $psi.EnvironmentVariables.Remove($k) }
        $p = [Diagnostics.Process]::Start($psi)
        $bytes = [Text.Encoding]::UTF8.GetBytes($Stdin)
        $p.StandardInput.BaseStream.Write($bytes, 0, $bytes.Length)
        $p.StandardInput.Close()
        $out = $p.StandardOutput.ReadToEnd()
        $err = $p.StandardError.ReadToEnd()
        $p.WaitForExit()
        [pscustomobject]@{ Out = $out; Err = $err; Code = $p.ExitCode }
    }

    function script:New-TestHome {
        $h = Join-Path $TestDrive ('home-' + [guid]::NewGuid().ToString('N'))
        $cfgDir = Join-Path $h 'claudecfg'
        New-Item -ItemType Directory $cfgDir -Force | Out-Null
        '{"oauthAccount":{"emailAddress":"alice@example.com","accountUuid":"u-1"}}' | Set-Content (Join-Path $cfgDir '.claude.json')
        @{ supabase_url = 'http://127.0.0.1:9'; anon_key = 'anon'; device_token = 'tok'; config_dir = $cfgDir; previous_statusline = $null } |
            ConvertTo-Json | Set-Content (Join-Path $h 'config.json') -Encoding UTF8
        $env:CLAUDE_MONITOR_HOME = $h
        return $h
    }

    function script:Get-Outbox {
        param([string]$Home_)
        @(Get-ChildItem (Join-Path $Home_ 'outbox') -Filter *.json -ErrorAction SilentlyContinue |
            ForEach-Object { [IO.File]::ReadAllText($_.FullName, [Text.Encoding]::UTF8) | ConvertFrom-Json })
    }

    function script:Invoke-Stop {
        param([string]$Transcript, [string]$Event = 'stop')
        $name = if ($Event -eq 'stop_failure') { 'StopFailure' } else { 'Stop' }
        $in = @{ session_id = 's1'; cwd = 'D:\x\proj'; hook_event_name = $name; transcript_path = $Transcript; error_type = 'rate_limit' } | ConvertTo-Json -Compress
        Invoke-Script 'hook.ps1' -Arguments '-Event', $Event -Stdin $in
    }
}

AfterAll {
    Remove-Item Env:\CLAUDE_MONITOR_HOME -ErrorAction SilentlyContinue
    foreach ($k in $script:savedEnv.Keys) { if ($script:savedEnv[$k]) { Set-Item ('Env:\' + $k) $script:savedEnv[$k] } }
}

Describe 'Get-LastAssistantText' {
    BeforeAll {
        # A non-assistant line of about $Bytes bytes (stands in for tool output, attachments, ...).
        function script:Pad([int]$Bytes) { '{"type":"system","subtype":"pad","content":"' + ('p' * $Bytes) + '","sessionId":"s1"}' }
    }
    It 'returns the text parts of the last assistant message, without thinking or tool use' {
        $t = New-AnsweredTranscript
        Get-LastAssistantText -TranscriptPath $t -Since $script:opened | Should -BeExactly "FINAL-PART-1`n`nFINAL-PART-2"
    }
    It 'returns empty when the last message is tool use only' {
        $t = Write-Transcript @(
            (New-Line 'user' 1 $null 'NEW-QUESTION'),
            (New-Line 'assistant' 2 'msg_a' (Text 'EARLIER-TEXT')),
            (New-Line 'assistant' 3 'msg_b' (ToolUse))
        )
        Get-LastAssistantText -TranscriptPath $t -Since $script:opened | Should -BeExactly ''
    }
    It 'ignores messages written before Since' {
        $t = Write-Transcript @(
            (New-Line 'assistant' -4 'msg_old' (Text 'OLD-ANSWER')),
            (New-Line 'user' 1 $null 'NEW-QUESTION')
        )
        Get-LastAssistantText -TranscriptPath $t -Since $script:opened | Should -BeExactly ''
    }
    It 'ignores subagent (sidechain) messages and unreadable lines' {
        $t = Write-Transcript @(
            (New-Line 'assistant' 2 'msg_a' (Text 'MAIN-ANSWER')),
            '{"type":"assistant", broken',
            (New-Line 'assistant' 3 'msg_s' (Text 'SUBAGENT-TEXT') -Sidechain)
        )
        Get-LastAssistantText -TranscriptPath $t -Since $script:opened | Should -BeExactly 'MAIN-ANSWER'
    }
    It 'returns empty for a missing or empty path' {
        Get-LastAssistantText -TranscriptPath (Join-Path $TestDrive 'none.jsonl') -Since $script:opened | Should -BeExactly ''
        Get-LastAssistantText -TranscriptPath '' -Since $script:opened | Should -BeExactly ''
    }
    It 'finds the answer in a long transcript, also when more than the first 1 MB follows it' {
        $before = @(1..120 | ForEach-Object { Pad 10000 })   # ~1.2 MB of older history
        $t = Write-Transcript ($before + @(
            (New-Line 'assistant' -1 'msg_old' (Text 'OLD-ANSWER')),
            (New-Line 'user' 1 $null 'NEW-QUESTION'),
            (New-Line 'assistant' 2 'msg_a' (Text 'FAR-ANSWER'))
        ))
        Get-LastAssistantText -TranscriptPath $t -Since $script:opened | Should -BeExactly 'FAR-ANSWER'
        $after = @(1..150 | ForEach-Object { Pad 10000 })    # ~1.5 MB written after the answer
        $t2 = Write-Transcript ($before + @(
            (New-Line 'user' 1 $null 'NEW-QUESTION'),
            (New-Line 'assistant' 2 'msg_a' (Text 'FAR-ANSWER'))
        ) + $after)
        Get-LastAssistantText -TranscriptPath $t2 -Since $script:opened | Should -BeExactly 'FAR-ANSWER'
    }
    It 'reads a message that straddles the window start completely' {
        $t = Write-Transcript @(
            (New-Line 'assistant' 2 'msg_a' (Text 'EARLIER-TEXT')),
            (New-Line 'user' 3 $null @([ordered]@{ type = 'tool_result'; tool_use_id = 'toolu_1'; content = 'TOOL-OUTPUT' })),
            (New-Line 'assistant' 4 'msg_b' (Text 'PART-1')),
            (Pad 6000),
            (New-Line 'assistant' 4 'msg_b' (Text 'PART-2'))
        )
        Get-LastAssistantText -TranscriptPath $t -Since $script:opened -WindowBytes 1024 | Should -BeExactly "PART-1`n`nPART-2"
    }
}

Describe 'Send-OutboxPayload' {
    BeforeAll {
        $script:cfg = [pscustomobject]@{ supabase_url = 'https://x.example'; anon_key = 'k'; device_token = 't' }
        $script:record = { param($Config, $Rpc, $Body) $script:calls += , @($Rpc, $Body); 'ok' }
        function script:New-AnswerItem([long]$Id, [string]$Transcript, $Since) {
            @{ rpc = 'prompt_answer'; id = $Id; transcript_path = $Transcript; since = $Since } | ConvertTo-Json -Compress | ConvertFrom-Json
        }
    }
    It 'extracts the answer from the transcript and routes it to prompt_answer' {
        $script:calls = @()
        $item = New-AnswerItem 42 (New-AnsweredTranscript) $script:opened.ToString('o')
        Send-OutboxPayload -Config $script:cfg -Payload $item -Call $script:record | Should -Be 'ok'
        $script:calls.Count | Should -Be 1
        $script:calls[0][0] | Should -Be 'prompt_answer'
        $script:calls[0][1].p_id | Should -Be 42
        $script:calls[0][1].p_answer | Should -BeExactly "FINAL-PART-1`n`nFINAL-PART-2"
        @($script:calls[0][1].Keys | Sort-Object) | Should -Be @('p_answer', 'p_id')
    }
    It 'sends an empty answer for a tool-use-only turn' {
        $script:calls = @()
        $t = Write-Transcript @((New-Line 'user' 1 $null 'NEW-QUESTION'), (New-Line 'assistant' 2 'msg_a' (ToolUse)))
        Send-OutboxPayload -Config $script:cfg -Payload (New-AnswerItem 43 $t $script:opened.ToString('o')) -Call $script:record | Out-Null
        $script:calls[0][1].p_answer | Should -BeExactly ''
    }
    It 'sends an empty answer when the opening time is missing or unreadable' {
        foreach ($since in $null, 'not a time') {
            $script:calls = @()
            Send-OutboxPayload -Config $script:cfg -Payload (New-AnswerItem 44 (New-AnsweredTranscript) $since) -Call $script:record | Out-Null
            $script:calls[0][1].p_answer | Should -BeExactly ''
        }
    }
    It 'sends everything else to report unchanged' {
        $script:calls = @()
        $payload = '{"v":"1.2.0","event":"stop"}' | ConvertFrom-Json
        Send-OutboxPayload -Config $script:cfg -Payload $payload -Call $script:record | Out-Null
        $script:calls[0][0] | Should -Be 'report'
        $script:calls[0][1].p_payload.event | Should -Be 'stop'
    }
    It 'posts to the RPC by name with the device token' {
        Mock Invoke-RestMethod -ModuleName ClaudeMonitor { $script:uri = $Uri; $script:body = [Text.Encoding]::UTF8.GetString($Body); 'ok' }
        $t = Write-Transcript @((New-Line 'assistant' 2 'msg_a' (Text 'A')))
        Send-OutboxPayload -Config $script:cfg -Payload (New-AnswerItem 7 $t $script:opened.ToString('o')) | Should -Be 'ok'
        $script:uri | Should -Be 'https://x.example/rest/v1/rpc/prompt_answer'
        $b = $script:body | ConvertFrom-Json
        $b.p_token | Should -Be 't'
        $b.p_id | Should -Be 7
        $b.p_answer | Should -Be 'A'
    }
}

Describe 'hook.ps1 stop with a prompt request' {
    It 'queues the request id, transcript path and opening time once and clears the marker' {
        $h = New-TestHome
        Save-SessionPrompt -SessionId 's1' -RequestId 42 -OpenedAt $script:opened
        $t = New-AnsweredTranscript
        $r = Invoke-Stop $t
        $r.Code | Should -Be 0
        $r.Out | Should -BeNullOrEmpty
        $items = @(Get-Outbox $h)
        $answers = @($items | Where-Object { $_.PSObject.Properties['rpc'] })
        $answers.Count | Should -Be 1
        $answers[0].rpc | Should -Be 'prompt_answer'
        $answers[0].id | Should -Be 42
        $answers[0].transcript_path | Should -Be $t
        ([datetime]::Parse($answers[0].since, $null, [Globalization.DateTimeStyles]::RoundtripKind)).ToUniversalTime() | Should -Be $script:opened
        $answers[0].PSObject.Properties.Name | Should -Not -Contain 'answer'
        @($items | Where-Object { $_.PSObject.Properties['event'] -and $_.event -eq 'stop' }).Count | Should -Be 1
        $st = Get-Content (Join-Path $h 'state\s1.json') -Raw | ConvertFrom-Json
        $st.PSObject.Properties.Name | Should -Not -Contain 'prompt_request_id'
        $st.PSObject.Properties.Name | Should -Not -Contain 'prompt_opened_at'

        # The next stop of the session is a normal turn: no second answer.
        Remove-Item (Join-Path $h 'outbox') -Recurse
        (Invoke-Stop $t).Code | Should -Be 0
        $items = @(Get-Outbox $h)
        $items.Count | Should -Be 1
        $items[0].event | Should -Be 'stop'
    }
    It 'a stop_failure ends the prompted turn too: it queues the answer once, then a later stop sends none' {
        $h = New-TestHome
        Save-SessionPrompt -SessionId 's1' -RequestId 47 -OpenedAt $script:opened
        $t = New-AnsweredTranscript
        $r = Invoke-Stop $t -Event 'stop_failure'
        $r.Code | Should -Be 0
        $r.Out | Should -BeNullOrEmpty
        $items = @(Get-Outbox $h)
        $answers = @($items | Where-Object { $_.PSObject.Properties['rpc'] })
        $answers.Count | Should -Be 1
        $answers[0].rpc | Should -Be 'prompt_answer'
        $answers[0].id | Should -Be 47
        $answers[0].transcript_path | Should -Be $t
        @($items | Where-Object { $_.PSObject.Properties['event'] -and $_.event -eq 'stop_failure' }).Count | Should -Be 1
        $st = Get-Content (Join-Path $h 'state\s1.json') -Raw | ConvertFrom-Json
        $st.PSObject.Properties.Name | Should -Not -Contain 'prompt_request_id'

        # First event wins: the Stop that may follow sends no second answer.
        Remove-Item (Join-Path $h 'outbox') -Recurse
        (Invoke-Stop $t).Code | Should -Be 0
        @(Get-Outbox $h | Where-Object { $_.PSObject.Properties['rpc'] }).Count | Should -Be 0
    }
    It 'does not read the transcript: a missing file still queues the item' {
        $h = New-TestHome
        Save-SessionPrompt -SessionId 's1' -RequestId 45 -OpenedAt $script:opened
        $missing = Join-Path $TestDrive 'not-there.jsonl'
        Invoke-Stop $missing | Out-Null
        $a = @(Get-Outbox $h | Where-Object { $_.PSObject.Properties['rpc'] })
        $a.Count | Should -Be 1
        $a[0].id | Should -Be 45
        $a[0].transcript_path | Should -Be $missing
    }
    It 'queues no opening time when the state has none' {
        $h = New-TestHome
        New-Item -ItemType Directory (Join-Path $h 'state') -Force | Out-Null
        '{"prompt_request_id":46}' | Set-Content (Join-Path $h 'state\s1.json') -Encoding UTF8
        Invoke-Stop (New-AnsweredTranscript) | Out-Null
        $a = @(Get-Outbox $h | Where-Object { $_.PSObject.Properties['rpc'] })
        $a.Count | Should -Be 1
        $a[0].since | Should -BeNullOrEmpty
    }
    It 'queues only the normal report without a marker' {
        $h = New-TestHome
        Invoke-Stop (New-AnsweredTranscript) | Out-Null
        $items = @(Get-Outbox $h)
        $items.Count | Should -Be 1
        $items[0].event | Should -Be 'stop'
        $items[0].PSObject.Properties.Name | Should -Not -Contain 'rpc'
    }
    It 'send.ps1 extracts and sends; the answer and prompt stay out of the log, also when sending fails' {
        $h = New-TestHome
        Save-SessionPrompt -SessionId 's1' -RequestId 44 -OpenedAt $script:opened
        $t = Write-Transcript @(
            (New-Line 'user' 1 $null 'NEW-QUESTION'),
            '{"type":"assistant","message":"SECRET-BROKEN-LINE',
            (New-Line 'assistant' 2 'msg_a' (Text 'SECRET-ANSWER'))
        )
        Invoke-Stop $t | Out-Null
        $f = @(Get-ChildItem (Join-Path $h 'outbox') -Filter *.json | Where-Object { (Get-Content $_.FullName -Raw) -match 'prompt_answer' })
        $f.Count | Should -Be 1
        (Invoke-Script 'send.ps1' -Arguments ('"' + $f[0].FullName + '"')).Code | Should -Be 0
        Test-Path $f[0].FullName | Should -BeFalse
        $log = Get-Content (Join-Path $h 'reporter.log') -Raw
        $log | Should -Match 'prompt_answer'
        $log | Should -Not -Match 'SECRET'
        $log | Should -Not -Match 'NEW-QUESTION'
    }
}
