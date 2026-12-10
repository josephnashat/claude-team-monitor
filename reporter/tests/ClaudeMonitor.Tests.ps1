
BeforeAll {
    $script:modulePath = Join-Path (Split-Path -Parent $PSScriptRoot) 'ClaudeMonitor.psm1'
    $script:fixture = Join-Path $PSScriptRoot 'fixtures\statusline.json'
    Import-Module $script:modulePath -Force
    # Claude Code sets these for hooks; the tests must not inherit them from the runner.
    $script:savedEnv = @{ CLAUDE_CONFIG_DIR = $env:CLAUDE_CONFIG_DIR; CLAUDE_PROJECT_DIR = $env:CLAUDE_PROJECT_DIR }
    Remove-Item Env:\CLAUDE_CONFIG_DIR, Env:\CLAUDE_PROJECT_DIR -ErrorAction SilentlyContinue
}

AfterAll {
    Remove-Item Env:\CLAUDE_MONITOR_HOME -ErrorAction SilentlyContinue
    foreach ($k in $script:savedEnv.Keys) { if ($script:savedEnv[$k]) { Set-Item ('Env:\' + $k) $script:savedEnv[$k] } }
}

function script:Set-TestHome { $env:CLAUDE_MONITOR_HOME = Join-Path $TestDrive ('home-' + [guid]::NewGuid().ToString('N')) }

Describe 'Get-ReporterHome' {
    BeforeEach { Set-TestHome }
    It 'uses the env override' {
        Get-ReporterHome | Should -Be $env:CLAUDE_MONITOR_HOME
    }
}

Describe 'Get-ClaudeAccount' {
    BeforeEach { Set-TestHome }
    It 'returns email and uuid from a custom config dir' {
        $dir = Join-Path $TestDrive 'cfg1'
        New-Item -ItemType Directory $dir | Out-Null
        '{"oauthAccount":{"emailAddress":"a@b.com","accountUuid":"u-1","other":"x"}}' | Set-Content (Join-Path $dir '.claude.json')
        $a = Get-ClaudeAccount -ConfigDir $dir
        $a.email | Should -Be 'a@b.com'
        $a.uuid | Should -Be 'u-1'
    }
    It 'returns null without oauthAccount' {
        $dir = Join-Path $TestDrive 'cfg2'
        New-Item -ItemType Directory $dir | Out-Null
        '{"foo":1}' | Set-Content (Join-Path $dir '.claude.json')
        Get-ClaudeAccount -ConfigDir $dir | Should -BeNullOrEmpty
    }
    It 'reads the account when project keys differ only in case' {
        $dir = Join-Path $TestDrive 'cfg3'
        New-Item -ItemType Directory $dir | Out-Null
        '{"projects":{"F:/Proj/Media":{"a":1},"f:/Proj/Media":{"a":2}},"oauthAccount":{"emailAddress":"c@d.com","accountUuid":"u-3"}}' | Set-Content (Join-Path $dir '.claude.json')
        $a = Get-ClaudeAccount -ConfigDir $dir
        $a.email | Should -Be 'c@d.com'
        $a.uuid | Should -Be 'u-3'
    }
    It 'returns null when the file is missing' {
        Get-ClaudeAccount -ConfigDir (Join-Path $TestDrive 'nope') | Should -BeNullOrEmpty
    }
    It 'reads <profile>\.claude.json for the default config dir' {
        $env:USERPROFILE_BAK = $env:USERPROFILE
        try {
            $env:USERPROFILE = Join-Path $TestDrive 'prof'
            New-Item -ItemType Directory (Join-Path $env:USERPROFILE '.claude') -Force | Out-Null
            '{"oauthAccount":{"emailAddress":"d@e.com","accountUuid":"u-2"}}' | Set-Content (Join-Path $env:USERPROFILE '.claude.json')
            (Get-ClaudeAccount -ConfigDir (Join-Path $env:USERPROFILE '.claude')).email | Should -Be 'd@e.com'
        } finally { $env:USERPROFILE = $env:USERPROFILE_BAK }
    }
}

Describe 'Get-GitBranch' {
    BeforeEach { Set-TestHome }
    It 'reads a branch name' {
        $r = Join-Path $TestDrive 'repo1'
        New-Item -ItemType Directory "$r\.git", "$r\sub\deep" -Force | Out-Null
        'ref: refs/heads/main' | Set-Content "$r\.git\HEAD"
        Get-GitBranch -Cwd "$r\sub\deep" | Should -Be 'main'
    }
    It 'returns a short sha for detached HEAD' {
        $r = Join-Path $TestDrive 'repo2'
        New-Item -ItemType Directory "$r\.git" -Force | Out-Null
        '0123456789abcdef0123456789abcdef01234567' | Set-Content "$r\.git\HEAD"
        Get-GitBranch -Cwd $r | Should -Be '0123456'
    }
    It 'follows a worktree .git file' {
        $r = Join-Path $TestDrive 'repo3'
        $g = Join-Path $TestDrive 'main\.git\worktrees\wt'
        New-Item -ItemType Directory $r, $g -Force | Out-Null
        'ref: refs/heads/feature/x' | Set-Content "$g\HEAD"
        "gitdir: $g" | Set-Content "$r\.git"
        Get-GitBranch -Cwd $r | Should -Be 'feature/x'
    }
    It 'returns null outside a repo' {
        $d = Join-Path $TestDrive 'plain'
        New-Item -ItemType Directory $d | Out-Null
        # TestDrive may sit inside no repo; walking up must end in null
        Get-GitBranch -Cwd $d | Should -BeNullOrEmpty
    }
}

Describe 'Get-DeviceContext' {
    BeforeEach { Set-TestHome }
    It 'returns computer/user/local_ip quickly and caches' {
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $d = Get-DeviceContext
        $sw.Stop()
        $d.computer | Should -Be $env:COMPUTERNAME
        $d.user | Should -Be $env:USERNAME
        $d.Keys | Should -Contain 'local_ip'
        $sw.ElapsedMilliseconds | Should -BeLessThan 1000
        Test-Path (Join-Path $env:CLAUDE_MONITOR_HOME 'state\device.json') | Should -BeTrue
        (Get-DeviceContext).local_ip | Should -Be $d.local_ip
    }
}

Describe 'New-ReportPayload' {
    BeforeEach { Set-TestHome }
    BeforeAll {
        $script:in = Get-Content $script:fixture -Raw | ConvertFrom-Json
        $script:acct = @{ email = 'a@b.com'; uuid = 'u-1' }
        $script:dev = @{ computer = 'PC'; user = 'me'; local_ip = '10.0.0.5' }
    }
    It 'maps the captured status line' {
        $p = New-ReportPayload -Event 'status' -HookInput $script:in -Account $script:acct -Device $script:dev
        $p.v | Should -Be '1.3.0'
        $p.event | Should -Be 'status'
        $p.limits.seven_day.pct | Should -Be 34
        $p.limits.five_hour.resets_at | Should -Be 1796728800
        $p.session.title | Should -Be 'Claude account status monitor'
        $p.session.project | Should -Be 'Claude Agent Monitor'
        $p.session.model | Should -Be 'claude-opus-5-5'
        $p.session.cc_version | Should -Be '2.1.339'
        $p.usage.output_tokens | Should -Be 547
        $p.usage.input_tokens | Should -Be 79456
        $p.usage.cost_usd | Should -Be 0.97363339
        $json = $p | ConvertTo-Json -Depth 8 -Compress
        $json | Should -Not -Match 'transcript_path'
        $json | Should -Not -Match 'prompt_id'
        $json | Should -Not -Match 'jsonl'
    }
    It 'omits usage/limits for non-status events and includes reason' {
        $p = New-ReportPayload -Event 'stop_failure' -HookInput $script:in -Account $null -Device $script:dev -Reason 'rate_limit'
        $p.ContainsKey('usage') | Should -BeFalse
        $p.ContainsKey('limits') | Should -BeFalse
        $p.reason | Should -Be 'rate_limit'
        $p.account | Should -BeNullOrEmpty
    }
    It 'omits a limits window without used_percentage and limits when none' {
        $o = Get-Content $script:fixture -Raw | ConvertFrom-Json
        $o.rate_limits.seven_day.PSObject.Properties.Remove('used_percentage')
        $p = New-ReportPayload -Event 'status' -HookInput $o -Account $null -Device $script:dev
        $p.limits.ContainsKey('seven_day') | Should -BeFalse
        $p.limits.ContainsKey('five_hour') | Should -BeTrue
        $o.PSObject.Properties.Remove('rate_limits')
        $p2 = New-ReportPayload -Event 'status' -HookInput $o -Account $null -Device $script:dev
        $p2.ContainsKey('limits') | Should -BeFalse
    }
    It 'sends only strings or null in session/device and truncates to 500' {
        $o = Get-Content $script:fixture -Raw | ConvertFrom-Json
        $o.session_name = 'x' * 900
        $p = New-ReportPayload -Event 'status' -HookInput $o -Account $null -Device @{ computer = 'PC'; user = $null; local_ip = $null }
        $p.session.title.Length | Should -Be 500
        foreach ($v in $p.session.Values) { ($null -eq $v -or $v -is [string]) | Should -BeTrue }
        foreach ($v in $p.device.Values) { ($null -eq $v -or $v -is [string]) | Should -BeTrue }
    }
    It 'clamps pct to 0..100' {
        $o = Get-Content $script:fixture -Raw | ConvertFrom-Json
        $o.rate_limits.five_hour.used_percentage = 100.4
        $o.rate_limits.seven_day.used_percentage = -1
        $p = New-ReportPayload -Event 'status' -HookInput $o -Account $null -Device $script:dev
        $p.limits.five_hour.pct | Should -Be 100
        $p.limits.seven_day.pct | Should -Be 0
    }
    It 'drops non-numeric fields instead of throwing' {
        $o = Get-Content $script:fixture -Raw | ConvertFrom-Json
        $o.rate_limits.five_hour.used_percentage = 'abc'
        $o.context_window.total_input_tokens = 'lots'
        $o.cost.total_cost_usd = @{ a = 1 }
        $p = New-ReportPayload -Event 'status' -HookInput $o -Account $null -Device $script:dev
        $p.limits.ContainsKey('five_hour') | Should -BeFalse
        $p.limits.seven_day.pct | Should -Be 34
        $p.usage.ContainsKey('input_tokens') | Should -BeFalse
        $p.usage.ContainsKey('cost_usd') | Should -BeFalse
        $p.usage.output_tokens | Should -Be 547
    }
    It 'gives a null project for root cwd values' {
        foreach ($c in '\', '/', 'D:\') {
            $o = [pscustomobject]@{ session_id = 's1'; cwd = $c }
            $p = New-ReportPayload -Event 'prompt' -HookInput $o -Account $null -Device $script:dev
            $p.session.project | Should -BeNullOrEmpty
        }
    }
    It 'falls back to cwd for project and tolerates missing fields' {
        $o = [pscustomobject]@{ session_id = 's1'; cwd = 'C:\a\b' }
        $p = New-ReportPayload -Event 'prompt' -HookInput $o -Account $null -Device $script:dev
        $p.session.cwd | Should -Be 'C:\a\b'
        $p.session.project | Should -Be 'b'
        $p.session.title | Should -BeNullOrEmpty
    }
    It 'takes the project from CLAUDE_PROJECT_DIR and keeps the real cwd' {
        $env:CLAUDE_PROJECT_DIR = 'D:\x\proj'
        try {
            $o = [pscustomobject]@{ session_id = 's1'; cwd = 'D:\x\proj\sub' }
            $p = New-ReportPayload -Event 'prompt' -HookInput $o -Account $null -Device $script:dev
            $p.session.project | Should -Be 'proj'
            $p.session.cwd | Should -Be 'D:\x\proj\sub'
        } finally { Remove-Item Env:\CLAUDE_PROJECT_DIR -ErrorAction SilentlyContinue }
    }
    It 'status line: project from workspace.project_dir, cwd from cwd' {
        $o = [pscustomobject]@{ session_id = 's1'; cwd = 'D:\x\proj\sub'; workspace = [pscustomobject]@{ current_dir = 'D:\x\proj\sub'; project_dir = 'D:\x\proj' } }
        $p = New-ReportPayload -Event 'status' -HookInput $o -Account $null -Device $script:dev
        $p.session.project | Should -Be 'proj'
        $p.session.cwd | Should -Be 'D:\x\proj\sub'
    }
}

Describe 'Test-ShouldSend' {
    BeforeEach { Set-TestHome }
    BeforeAll {
        function script:Mk($pct, $ev) {
            if (-not $ev) { $ev = 'status' }
            @{ event = $ev; session = @{ id = 's1'; model = 'm'; title = 't'; project = 'p' }
               limits = @{ five_hour = @{ pct = $pct; resets_at = 1 } } }
        }
    }
    It 'follows the throttle rules' {
        $t0 = [datetime]'2026-12-08T10:00:00'
        Test-ShouldSend -SessionId 's1' -Payload (Mk 20) -Now $t0 | Should -BeTrue
        Test-ShouldSend -SessionId 's1' -Payload (Mk 20.4) -Now $t0.AddSeconds(10) | Should -BeFalse
        Test-ShouldSend -SessionId 's1' -Payload (Mk 35) -Now $t0.AddSeconds(10) | Should -BeTrue
        Test-ShouldSend -SessionId 's1' -Payload (Mk 35) -Now $t0.AddSeconds(20) | Should -BeFalse
        Test-ShouldSend -SessionId 's1' -Payload (Mk 35) -Now $t0.AddSeconds(311) | Should -BeTrue
    }
    It 'sends on state, model, title or project change' {
        $t0 = [datetime]'2026-12-08T10:00:00'
        Test-ShouldSend -SessionId 's2' -Payload (Mk 20) -Now $t0 | Should -BeTrue
        Test-ShouldSend -SessionId 's2' -Payload (Mk 20 'prompt') -Now $t0.AddSeconds(1) | Should -BeTrue
        $p = Mk 20 'prompt'; $p.session.model = 'other'
        Test-ShouldSend -SessionId 's2' -Payload $p -Now $t0.AddSeconds(2) | Should -BeTrue
        $p = Mk 20 'prompt'; $p.session.model = 'other'; $p.session.title = 'new'
        Test-ShouldSend -SessionId 's2' -Payload $p -Now $t0.AddSeconds(3) | Should -BeTrue
        $p.session.project = 'q'
        Test-ShouldSend -SessionId 's2' -Payload $p -Now $t0.AddSeconds(4) | Should -BeTrue
        Test-ShouldSend -SessionId 's2' -Payload $p -Now $t0.AddSeconds(5) | Should -BeFalse
    }
    It 'keeps a remembered session account when it rewrites the state file' {
        Save-SessionAccount -SessionId 's3' -Account @{ email = 'a@b.com'; uuid = 'u-1' }
        $p = Mk 20; $p.account = $null
        Test-ShouldSend -SessionId 's3' -Payload $p -Now ([datetime]'2026-12-08T10:00:00') | Should -BeTrue
        (Get-SessionAccount -SessionId 's3').email | Should -Be 'a@b.com'
    }
    It 'keeps an open prompt request when it rewrites the state file' {
        $f = Join-Path $env:CLAUDE_MONITOR_HOME 'state\s4.json'
        New-Item -ItemType Directory -Path (Split-Path -Parent $f) -Force | Out-Null
        Set-Content -LiteralPath $f -Encoding UTF8 -Value '{"prompt_request_id":77,"prompt_opened_at":"2026-12-08T09:59:00.0000000Z","sent":"2026-12-08T09:00:00"}'
        Test-ShouldSend -SessionId 's4' -Payload (Mk 20) -Now ([datetime]'2026-12-08T10:00:00') | Should -BeTrue
        $st = Get-Content -LiteralPath $f -Raw -Encoding UTF8 | ConvertFrom-Json
        $st.prompt_request_id | Should -Be 77
        $st.prompt_opened_at | Should -Be '2026-12-08T09:59:00.0000000Z'
    }
}

Describe 'Session account memory' {
    BeforeEach { Set-TestHome }
    It 'remembers the last account per session' {
        Get-SessionAccount -SessionId 'sx' | Should -BeNullOrEmpty
        Save-SessionAccount -SessionId 'sx' -Account @{ email = 'a@b.com'; uuid = 'u-1' }
        Save-SessionAccount -SessionId 'sy' -Account @{ email = 'c@d.com'; uuid = $null }
        $a = Get-SessionAccount -SessionId 'sx'
        $a.email | Should -Be 'a@b.com'
        $a.uuid | Should -Be 'u-1'
        (Get-SessionAccount -SessionId 'sy').email | Should -Be 'c@d.com'
    }
}

Describe 'Resolve-ClaudeConfigDir' {
    AfterEach { Remove-Item Env:\CLAUDE_CONFIG_DIR -ErrorAction SilentlyContinue }
    It 'prefers CLAUDE_CONFIG_DIR, then config.json config_dir, then the default' {
        $env:CLAUDE_CONFIG_DIR = 'D:\env-cfg'
        Resolve-ClaudeConfigDir ([pscustomobject]@{ config_dir = 'D:\cfg' }) | Should -Be 'D:\env-cfg'
        Remove-Item Env:\CLAUDE_CONFIG_DIR
        Resolve-ClaudeConfigDir ([pscustomobject]@{ config_dir = 'D:\cfg' }) | Should -Be 'D:\cfg'
        Resolve-ClaudeConfigDir $null | Should -Be (Join-Path $env:USERPROFILE '.claude')
    }
    It 'uses the default folder when installed into several and no env var is set' {
        $cfg = [pscustomobject]@{ config_dir = 'D:\b'; config_dirs = [pscustomobject]@{ 'd:\a' = [pscustomobject]@{ config_dir = 'D:\a' }; 'd:\b' = [pscustomobject]@{ config_dir = 'D:\b' } } }
        Resolve-ClaudeConfigDir $cfg | Should -Be (Join-Path $env:USERPROFILE '.claude')
    }
}

Describe 'Get-PreviousStatusline' {
    It 'looks up the entry of the given folder' {
        $cfg = [pscustomobject]@{ config_dir = 'D:\b'; config_dirs = [pscustomobject]@{
                'd:\a' = [pscustomobject]@{ config_dir = 'D:\a'; previous_statusline = 'a.cmd' }
                'd:\b' = [pscustomobject]@{ config_dir = 'D:\b'; previous_statusline = 'b.cmd' } } }
        Get-PreviousStatusline $cfg 'D:\A\' | Should -Be 'a.cmd'
        Get-PreviousStatusline $cfg 'D:\b' | Should -Be 'b.cmd'
        Get-PreviousStatusline $cfg 'D:\c' | Should -BeNullOrEmpty
    }
    It 'reads the legacy single-value config for its folder only' {
        $cfg = [pscustomobject]@{ config_dir = 'D:\a'; previous_statusline = 'old.cmd' }
        Get-PreviousStatusline $cfg 'D:\a' | Should -Be 'old.cmd'
        Get-PreviousStatusline $cfg 'D:\other' | Should -BeNullOrEmpty
    }
}

Describe 'Invoke-ReportCall' {
    It 'enables TLS 1.2' {
        $saved = [Net.ServicePointManager]::SecurityProtocol
        try {
            [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls11
            Mock Invoke-RestMethod -ModuleName ClaudeMonitor { 'ok' }
            Invoke-ReportCall -Config ([pscustomobject]@{ supabase_url = 'https://x.example'; anon_key = 'k'; device_token = 't' }) -Payload @{ event = 'prompt' } | Should -Be 'ok'
            ([Net.ServicePointManager]::SecurityProtocol -band [Net.SecurityProtocolType]::Tls12) | Should -Be ([Net.SecurityProtocolType]::Tls12)
        } finally { [Net.ServicePointManager]::SecurityProtocol = $saved }
    }
}

Describe 'Write-ReporterLog' {
    BeforeEach { Set-TestHome }
    It 'appends lines' {
        Write-ReporterLog 'hello'
        (Get-Content (Join-Path $env:CLAUDE_MONITOR_HOME 'reporter.log') -Raw) | Should -Match 'hello'
    }
    It 'truncates to the last 512 KB past 1 MB' {
        New-Item -ItemType Directory $env:CLAUDE_MONITOR_HOME -Force | Out-Null
        $log = Join-Path $env:CLAUDE_MONITOR_HOME 'reporter.log'
        [IO.File]::WriteAllText($log, ('a' * 1100000))
        Write-ReporterLog 'marker-line'
        $len = (Get-Item $log).Length
        $len | Should -BeLessThan 600000
        $len | Should -BeGreaterThan 500000
        (Get-Content $log -Raw) | Should -Match 'marker-line'
    }
}
