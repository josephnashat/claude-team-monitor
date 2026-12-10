BeforeAll {
    Import-Module (Join-Path (Split-Path -Parent $PSScriptRoot) 'Switch.psm1') -Force
    $script:origProfile = $env:USERPROFILE
    $script:sid = '0b6a1f9e-3c2d-4e5f-8a7b-1c2d3e4f5a6b'

    # Fake `claude auth status --text`: folder (full path, lower case) -> @{ email; signed } .
    function script:New-FakeRun {
        param([hashtable]$Table)
        return {
            param($ConfigDir)
            $e = $Table[([IO.Path]::GetFullPath($ConfigDir).TrimEnd('\').ToLowerInvariant())]
            if ($e -and $e.signed) {
                return @{ ExitCode = 0; Output = "Login method: Claude Team account`nOrganization: Fue-Team`nEmail: $($e.email)`nSign-in ends: between 2027-01-05 and 2027-01-08 (2027-01-08T05:35:03.149Z)" }
            }
            return @{ ExitCode = 1; Output = 'Not logged in. Run claude auth login to authenticate.' }
        }.GetNewClosure()
    }
    function script:Key { param([string]$Dir) [IO.Path]::GetFullPath($Dir).TrimEnd('\').ToLowerInvariant() }
    function script:Write-Utf8 { param([string]$Path, [string]$Text) New-Item -ItemType Directory -Path (Split-Path -Parent $Path) -Force | Out-Null; [IO.File]::WriteAllText($Path, $Text, (New-Object Text.UTF8Encoding $false)) }
    function script:Write-ReporterConfig {
        param($Dirs)
        Write-Utf8 (Join-Path $env:CLAUDE_MONITOR_HOME 'config.json') (([ordered]@{ supabase_url = 'https://x.supabase.co'; anon_key = 'anon'; device_token = 'cam_x'; config_dir = $null; config_dirs = $Dirs }) | ConvertTo-Json -Depth 10)
    }
}

AfterAll {
    $env:USERPROFILE = $script:origProfile
    Remove-Item Env:\CLAUDE_MONITOR_HOME -ErrorAction SilentlyContinue
}

Describe 'Switch.psm1' {
BeforeEach {
    $script:up = Join-Path $TestDrive ('user-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $script:up -Force | Out-Null
    $env:USERPROFILE = $script:up
    $env:CLAUDE_MONITOR_HOME = Join-Path $script:up 'monitor'
    New-Item -ItemType Directory -Path $env:CLAUDE_MONITOR_HOME -Force | Out-Null
    $script:normal = Join-Path $script:up '.claude'
    New-Item -ItemType Directory -Path $script:normal -Force | Out-Null
}

Describe 'Get-AccountsRoot / ConvertTo-SafeLabel' {
    It 'puts account folders under USERPROFILE\.claude-accounts' {
        Get-AccountsRoot | Should -Be (Join-Path $script:up '.claude-accounts')
    }
    It 'sanitises labels' {
        ConvertTo-SafeLabel '..\..\x' | Should -Be '_.._x'
        ConvertTo-SafeLabel 'aiagent7' | Should -Be 'aiagent7'
        ConvertTo-SafeLabel "$([char]0xE4) b" | Should -Be '__b'
        ConvertTo-SafeLabel '...' | Should -Be 'account'
        ConvertTo-SafeLabel '' | Should -Be 'account'
        (ConvertTo-SafeLabel ('a' * 60)).Length | Should -Be 40
    }
}

Describe 'Get-LoginStatus' {
    It 'parses a signed-in status' {
        $run = { param($ConfigDir) @{ ExitCode = 0; Output = @('Login method: Claude Team account', 'Organization: Fue-Team', 'Email: someone@example.com', 'Sign-in ends: between 2027-01-05 and 2027-01-08 (2027-01-08T05:35:03.149Z)') } }
        $s = Get-LoginStatus -ConfigDir $script:normal -Run $run
        $s.signed_in | Should -BeTrue
        $s.email | Should -Be 'someone@example.com'
        $s.ends_at | Should -Be '2027-01-08T05:35:03.149Z'
    }
    It 'reports not logged in on exit code 1' {
        $run = { param($ConfigDir) @{ ExitCode = 1; Output = 'Not logged in. Run claude auth login to authenticate.' } }
        $s = Get-LoginStatus -ConfigDir $script:normal -Run $run
        $s.signed_in | Should -BeFalse
        $s.email | Should -BeNullOrEmpty
        $s.ends_at | Should -BeNullOrEmpty
    }
    It 'passes the folder to the runner and survives a throwing runner' {
        $script:seen = $null
        Get-LoginStatus -ConfigDir 'C:\x\y' -Run { param($ConfigDir) $script:seen = $ConfigDir; @{ ExitCode = 1; Output = '' } } | Out-Null
        $script:seen | Should -Be 'C:\x\y'
        (Get-LoginStatus -ConfigDir 'C:\x' -Run { param($ConfigDir) throw 'boom' }).signed_in | Should -BeFalse
    }
    It 'marks the result known only for a real answer' {
        (Get-LoginStatus -ConfigDir 'C:\x' -Run { param($ConfigDir) @{ ExitCode = 0; Output = 'Email: a@b.com' } }).known | Should -BeTrue
        (Get-LoginStatus -ConfigDir 'C:\x' -Run { param($ConfigDir) @{ ExitCode = 1; Output = 'Not logged in. Run claude auth login to authenticate.' } }).known | Should -BeTrue
        (Get-LoginStatus -ConfigDir 'C:\x' -Run { param($ConfigDir) throw 'boom' }).known | Should -BeFalse
        (Get-LoginStatus -ConfigDir 'C:\x' -Run { param($ConfigDir) @{ ExitCode = -1; Output = '' } }).known | Should -BeFalse
        (Get-LoginStatus -ConfigDir 'C:\x' -Run { param($ConfigDir) @{ ExitCode = 9009; Output = "'claude' is not recognized" } }).known | Should -BeFalse
        (Get-LoginStatus -ConfigDir 'C:\x' -Run { param($ConfigDir) @{ ExitCode = 0; Output = 'something else' } }).known | Should -BeFalse
    }
}

Describe 'Get-KnownFolders / Get-LoginReport' {
    It 'uses the default folder plus every account folder' {
        $root = Get-AccountsRoot
        New-Item -ItemType Directory -Path (Join-Path $root 'a1'), (Join-Path $root 'a2') -Force | Out-Null
        $k = @(Get-KnownFolders | ForEach-Object { Key $_ })
        $k | Should -Contain (Key $script:normal)
        $k | Should -Contain (Key (Join-Path $root 'a1'))
        $k | Should -Contain (Key (Join-Path $root 'a2'))
        $k.Count | Should -Be 3
    }
    It 'uses installed config_dirs instead of the default and does not list a folder twice' {
        $other = Join-Path $script:up 'customclaude'
        $a1 = Join-Path (Get-AccountsRoot) 'a1'
        New-Item -ItemType Directory -Path $other, $a1 -Force | Out-Null
        Write-ReporterConfig ([ordered]@{ (Key $other) = @{ config_dir = $other }; (Key $a1) = @{ config_dir = $a1 } })
        $k = @(Get-KnownFolders | ForEach-Object { Key $_ })
        $k | Should -Not -Contain (Key $script:normal)
        $k | Should -Contain (Key $other)
        $k.Count | Should -Be 2
    }
    It 'keeps the default folder when config_dirs holds only account folders' {
        $a1 = Join-Path (Get-AccountsRoot) 'a1'
        New-Item -ItemType Directory -Path $a1 -Force | Out-Null
        Write-ReporterConfig ([ordered]@{ (Key $a1) = @{ config_dir = $a1 } })
        $k = @(Get-KnownFolders | ForEach-Object { Key $_ })
        $k | Should -Contain (Key $script:normal)
        $k | Should -Contain (Key $a1)
        $k.Count | Should -Be 2
    }
    It 'falls back to the default folder and account folders when config.json is malformed' {
        New-Item -ItemType Directory -Path (Join-Path (Get-AccountsRoot) 'a1') -Force | Out-Null
        Write-Utf8 (Join-Path $env:CLAUDE_MONITOR_HOME 'config.json') '{ not json'
        $k = @(Get-KnownFolders | ForEach-Object { Key $_ })
        $k | Should -Contain (Key $script:normal)
        $k | Should -Contain (Key (Join-Path (Get-AccountsRoot) 'a1'))
        $k.Count | Should -Be 2
    }
    It 'skips folders whose login state is unknown' {
        New-Item -ItemType Directory -Path (Join-Path (Get-AccountsRoot) 'a1') -Force | Out-Null
        $run = { param($ConfigDir) if ((Split-Path -Leaf $ConfigDir) -eq 'a1') { @{ ExitCode = 2; Output = 'Email: x@example.com' } } else { @{ ExitCode = 0; Output = 'Email: dev@example.com' } } }
        $r = @(Get-LoginReport -Run $run)
        $r.Count | Should -Be 1
        $r[0].email | Should -Be 'dev@example.com'
    }
    It 'reports emails, skips folders with none, and dedupes with signed-in winning' {
        $root = Get-AccountsRoot
        foreach ($n in 'a1', 'a1-2', 'empty') { New-Item -ItemType Directory -Path (Join-Path $root $n) -Force | Out-Null }
        $run = {
            param($ConfigDir)
            switch ((Split-Path -Leaf $ConfigDir)) {
                '.claude' { @{ ExitCode = 0; Output = "Email: dev@example.com`nSign-in ends: between x and y (2027-01-08T05:35:03.149Z)" } }
                'a1' { @{ ExitCode = 1; Output = 'Email: AI1@example.com' } }
                'a1-2' { @{ ExitCode = 0; Output = "Email: ai1@example.com`nSign-in ends: between x and y (2027-02-01T00:00:00.000Z)" } }
                default { @{ ExitCode = 1; Output = 'Not logged in. Run claude auth login to authenticate.' } }
            }
        }
        $r = @(Get-LoginReport -Run $run)
        $r.Count | Should -Be 2
        $ai = $r | Where-Object { $_.email -ieq 'ai1@example.com' }
        $ai.signed_in | Should -BeTrue
        $ai.ends_at | Should -Be '2027-02-01T00:00:00.000Z'
        ($r | Where-Object { $_.email -eq 'dev@example.com' }).signed_in | Should -BeTrue
    }
}

Describe 'Resolve-TargetFolder' {
    It 'prefers a known folder signed in to the target email (case-insensitive)' {
        $run = New-FakeRun @{ (Key $script:normal) = @{ email = 'AI7@example.com'; signed = $true } }
        $r = Resolve-TargetFolder -Email 'ai7@example.com' -Label 'aiagent7' -Run $run
        (Key $r.folder) | Should -Be (Key $script:normal)
        $r.signed_in | Should -BeTrue
        Test-Path (Join-Path (Get-AccountsRoot) 'aiagent7') | Should -BeFalse
    }
    It 'creates the label folder when it does not exist' {
        $r = Resolve-TargetFolder -Email 'ai7@example.com' -Label 'aiagent7' -Run (New-FakeRun @{})
        (Key $r.folder) | Should -Be (Key (Join-Path (Get-AccountsRoot) 'aiagent7'))
        $r.signed_in | Should -BeFalse
        Test-Path -LiteralPath $r.folder -PathType Container | Should -BeTrue
    }
    It 'reuses a signed-out label folder with the same email or none' {
        $f = Join-Path (Get-AccountsRoot) 'aiagent7'
        New-Item -ItemType Directory -Path $f -Force | Out-Null
        (Key (Resolve-TargetFolder -Email 'ai7@example.com' -Label 'aiagent7' -Run (New-FakeRun @{})).folder) | Should -Be (Key $f)
    }
    It 'does not reuse a label folder signed in to a different email (-2, -3)' {
        $root = Get-AccountsRoot
        New-Item -ItemType Directory -Path (Join-Path $root 'aiagent7'), (Join-Path $root 'aiagent7-2') -Force | Out-Null
        $run = New-FakeRun @{
            (Key (Join-Path $root 'aiagent7')) = @{ email = 'other@example.com'; signed = $true }
            (Key (Join-Path $root 'aiagent7-2')) = @{ email = 'third@example.com'; signed = $true }
        }
        $r = Resolve-TargetFolder -Email 'ai7@example.com' -Label 'aiagent7' -Run $run
        (Key $r.folder) | Should -Be (Key (Join-Path $root 'aiagent7-3'))
        $r.signed_in | Should -BeFalse
        Test-Path -LiteralPath $r.folder | Should -BeTrue
    }
    It 'treats an existing label folder as taken when its login check fails' {
        $root = Get-AccountsRoot
        New-Item -ItemType Directory -Path (Join-Path $root 'aiagent7') -Force | Out-Null
        $r = Resolve-TargetFolder -Email 'ai7@example.com' -Label 'aiagent7' -Run { param($ConfigDir) throw 'boom' }
        (Key $r.folder) | Should -Be (Key (Join-Path $root 'aiagent7-2'))
        $r.signed_in | Should -BeFalse
        Remove-Item -LiteralPath $r.folder
        $r = Resolve-TargetFolder -Email 'ai7@example.com' -Label 'aiagent7' -Run { param($ConfigDir) @{ ExitCode = 9009; Output = "'claude' is not recognized" } }
        (Key $r.folder) | Should -Be (Key (Join-Path $root 'aiagent7-2'))
    }
    It 'sanitises the label before building the path' {
        $r = Resolve-TargetFolder -Email 'ai7@example.com' -Label '..\..\x' -Run (New-FakeRun @{})
        (Key (Split-Path -Parent $r.folder)) | Should -Be (Key (Get-AccountsRoot))
        Split-Path -Leaf $r.folder | Should -Be '_.._x'
    }
}

Describe 'Find-Transcript' {
    It 'picks the newest copy and reads the last cwd' {
        $a = Join-Path (Get-AccountsRoot) 'a1'
        $old = Join-Path $script:normal "projects\C--work-app\$script:sid.jsonl"
        $new = Join-Path $a "projects\C--work-app\$script:sid.jsonl"
        Write-Utf8 $old '{"cwd":"C:\\old"}'
        Write-Utf8 $new ("{`"type`":`"x`",`"cwd`":`"C:\\work\\first`"}`n{`"cwd`":`"C:\\work\\app`",`"message`":`"hi`"}`n{`"type`":`"summary`"}`n")
        (Get-Item -LiteralPath $old).LastWriteTimeUtc = [datetime]::UtcNow.AddHours(-1)
        $t = Find-Transcript -SessionId $script:sid
        $t.path | Should -Be $new
        $t.project_dir_name | Should -Be 'C--work-app'
        $t.cwd | Should -Be 'C:\work\app'
    }
    It 'returns $null when there is no transcript or the id is not a session id' {
        Find-Transcript -SessionId $script:sid | Should -BeNullOrEmpty
        Write-Utf8 (Join-Path $script:normal 'projects\p\x; rm.jsonl') '{"cwd":"C:\\a"}'
        Find-Transcript -SessionId 'x; rm' | Should -BeNullOrEmpty
        Find-Transcript -SessionId '*' | Should -BeNullOrEmpty
    }
    It 'returns cwd $null when no line has one' {
        Write-Utf8 (Join-Path $script:normal "projects\p\$script:sid.jsonl") '{"type":"summary"}'
        (Find-Transcript -SessionId $script:sid -Folders @($script:normal)).cwd | Should -BeNullOrEmpty
    }
}

Describe 'Sync-AccountFolder' {
    BeforeEach {
        $script:target = Join-Path (Get-AccountsRoot) 'aiagent7'
        New-Item -ItemType Directory -Path $script:target -Force | Out-Null
        Write-Utf8 (Join-Path $script:normal 'settings.json') '{"statusLine":{"command":"x"}}'
        Write-Utf8 (Join-Path $script:normal 'CLAUDE.md') '# mine'
        Write-Utf8 (Join-Path $script:normal 'commands\notify-joe.md') 'cmd'
        Write-Utf8 (Join-Path $script:normal 'skills\s1\SKILL.md') 'skill'
        Write-Utf8 (Join-Path $script:normal '.credentials.json') '{"secret":"never"}'
        Write-Utf8 (Join-Path $script:target 'settings.json') '{"old":true}'
    }
    It 'copies settings, CLAUDE.md and folders but never .credentials.json' {
        Sync-AccountFolder -Source $script:normal -Target $script:target -Cwd 'C:\work\app'
        Get-Content -Raw (Join-Path $script:target 'settings.json') | Should -Be '{"statusLine":{"command":"x"}}'
        Get-Content -Raw (Join-Path $script:target 'CLAUDE.md') | Should -Be '# mine'
        Get-Content -Raw (Join-Path $script:target 'commands\notify-joe.md') | Should -Be 'cmd'
        Get-Content -Raw (Join-Path $script:target 'skills\s1\SKILL.md') | Should -Be 'skill'
        Test-Path (Join-Path $script:target 'agents') | Should -BeFalse
        Test-Path (Join-Path $script:target '.credentials.json') | Should -BeFalse
    }
    It 'copies trust only when the normal folder trusted the cwd (key match ignores case)' {
        # The default folder keeps its state in %USERPROFILE%\.claude.json.
        Write-Utf8 (Join-Path $script:up '.claude.json') '{"projects":{"c:/work/app":{"hasTrustDialogAccepted":true},"C:/work/other":{"hasTrustDialogAccepted":false}}}'
        Write-Utf8 (Join-Path $script:target '.claude.json') '{"oauthAccount":{"emailAddress":"ai7@example.com"},"projects":{}}'
        Sync-AccountFolder -Source $script:normal -Target $script:target -Cwd 'C:\work\app'
        $j = Get-Content -Raw (Join-Path $script:target '.claude.json') | ConvertFrom-Json
        $j.projects.'C:/work/app'.hasTrustDialogAccepted | Should -BeTrue
        $j.oauthAccount.emailAddress | Should -Be 'ai7@example.com'

        Sync-AccountFolder -Source $script:normal -Target $script:target -Cwd 'C:\work\other'
        Sync-AccountFolder -Source $script:normal -Target $script:target -Cwd 'C:\work\never'
        $j = Get-Content -Raw (Join-Path $script:target '.claude.json') | ConvertFrom-Json
        $j.projects.PSObject.Properties.Name | Should -Be @('C:/work/app')
    }
    It 'reads trust from <folder>\.claude.json for a non-default source and creates the target file' {
        $src = Join-Path $script:up 'customclaude'
        Write-Utf8 (Join-Path $src '.claude.json') '{"projects":{"D:/Development/Claude Agent Monitor":{"hasTrustDialogAccepted":true}}}'
        Sync-AccountFolder -Source $src -Target $script:target -Cwd 'D:\Development\Claude Agent Monitor'
        $j = Get-Content -Raw (Join-Path $script:target '.claude.json') | ConvertFrom-Json
        $j.projects.'D:/Development/Claude Agent Monitor'.hasTrustDialogAccepted | Should -BeTrue
    }
    It 'registers the target in config_dirs with the source previous status line' {
        Write-ReporterConfig ([ordered]@{ (Key $script:normal) = @{ config_dir = $script:normal; previous_statusline = 'old-sl'; previous_statusline_object = @{ type = 'command'; command = 'old-sl' } } })
        Sync-AccountFolder -Source $script:normal -Target $script:target -Cwd 'C:\work\app'
        $cfg = Get-Content -Raw (Join-Path $env:CLAUDE_MONITOR_HOME 'config.json') | ConvertFrom-Json
        $cfg.device_token | Should -Be 'cam_x'
        $e = $cfg.config_dirs.(Key $script:target)
        $e.config_dir | Should -Be $script:target
        $e.previous_statusline | Should -Be 'old-sl'
        $e.previous_statusline_object.command | Should -Be 'old-sl'
        $cfg.config_dirs.(Key $script:normal).previous_statusline | Should -Be 'old-sl'
    }
    It 'never changes a target outside .claude-accounts (the developer''s normal folder)' {
        $src = Join-Path (Get-AccountsRoot) 'aiagent3'
        Write-Utf8 (Join-Path $src 'settings.json') '{"theme":"light"}'
        Write-Utf8 (Join-Path $src '.claude.json') '{"projects":{"C:/work/app":{"hasTrustDialogAccepted":true}}}'
        Write-ReporterConfig ([ordered]@{ (Key $script:normal) = @{ config_dir = $script:normal } })
        $before = Get-Content -Raw (Join-Path $env:CLAUDE_MONITOR_HOME 'config.json')
        Sync-AccountFolder -Source $src -Target $script:normal -Cwd 'C:\work\app'
        Get-Content -Raw (Join-Path $script:normal 'settings.json') | Should -Be '{"statusLine":{"command":"x"}}'
        Test-Path (Join-Path $script:up '.claude.json') | Should -BeFalse
        Get-Content -Raw (Join-Path $env:CLAUDE_MONITOR_HOME 'config.json') | Should -Be $before
    }
    It 'does nothing when Source and Target are the same folder' {
        Write-ReporterConfig ([ordered]@{ (Key $script:target) = @{ config_dir = $script:target; previous_statusline = 'keep' } })
        Write-Utf8 (Join-Path $script:target '.claude.json') '{"projects":{"C:/work/app":{"hasTrustDialogAccepted":true}}}'
        $before = Get-Content -Raw (Join-Path $env:CLAUDE_MONITOR_HOME 'config.json')
        Sync-AccountFolder -Source $script:target.ToUpperInvariant() -Target $script:target -Cwd 'C:\work\app'
        Get-Content -Raw (Join-Path $env:CLAUDE_MONITOR_HOME 'config.json') | Should -Be $before
        Get-Content -Raw (Join-Path $script:target 'settings.json') | Should -Be '{"old":true}'
        Get-Content -Raw (Join-Path $script:target '.claude.json') | Should -Be '{"projects":{"C:/work/app":{"hasTrustDialogAccepted":true}}}'
    }
}

Describe 'Copy-Transcript' {
    It 'copies the transcript and its sibling folder under the same project dir name' {
        $src = Join-Path $script:normal "projects\C--work-app\$script:sid.jsonl"
        Write-Utf8 $src '{"cwd":"C:\\work\\app"}'
        Write-Utf8 (Join-Path $script:normal "projects\C--work-app\$script:sid\subagents\a.jsonl") 'sub'
        $target = Join-Path (Get-AccountsRoot) 'aiagent7'
        $dest = Join-Path $target "projects\C--work-app\$script:sid.jsonl"
        Write-Utf8 $dest 'older copy'
        Write-Utf8 (Join-Path $target "projects\C--work-app\$script:sid\subagents\a.jsonl") 'older sub'
        Copy-Transcript -Transcript @{ path = $src; project_dir_name = 'C--work-app'; cwd = 'C:\work\app' } -Target $target
        Get-Content -Raw $dest | Should -Be '{"cwd":"C:\\work\\app"}'
        Get-Content -Raw (Join-Path $target "projects\C--work-app\$script:sid\subagents\a.jsonl") | Should -Be 'sub'
        Test-Path (Join-Path $target "projects\C--work-app\$script:sid\$script:sid") | Should -BeFalse
    }
    It 'does nothing when the transcript already lives in the target' {
        $target = Join-Path (Get-AccountsRoot) 'aiagent7'
        $src = Join-Path $target "projects\C--work-app\$script:sid.jsonl"
        Write-Utf8 $src 'same'
        { Copy-Transcript -Transcript @{ path = $src; project_dir_name = 'C--work-app'; cwd = 'C:\x' } -Target $target } | Should -Not -Throw
        Get-Content -Raw $src | Should -Be 'same'
    }
}

Describe 'Invoke-PrepareSwitch' {
    BeforeEach {
        $script:cwd = Join-Path $script:up 'work'
        New-Item -ItemType Directory -Path $script:cwd -Force | Out-Null
        Write-ReporterConfig ([ordered]@{})
        $script:src = Join-Path $script:normal "projects\C--work-app\$script:sid.jsonl"
        Write-Utf8 $script:src ((@{ cwd = $script:cwd } | ConvertTo-Json -Compress) + "`n")
        $script:run = New-FakeRun @{}
    }
    It 'refuses while the old session is running and copies nothing' {
        Mock Copy-Transcript -ModuleName Switch { }
        $r = Invoke-PrepareSwitch -SessionId $script:sid -Email 'new@example.com' -Label 'aiagent7' -Run $script:run -IsRunning { $true }
        $r.ok | Should -BeFalse
        $r.reason | Should -Be 'still_open'
        Should -Invoke Copy-Transcript -ModuleName Switch -Times 0 -Exactly
        Test-Path (Join-Path (Get-AccountsRoot) 'aiagent7') | Should -BeFalse
    }
    It 'copies the transcript and returns a resume command with no continue prompt' {
        $r = Invoke-PrepareSwitch -SessionId $script:sid -Email 'new@example.com' -Label 'aiagent7' -Run $script:run -IsRunning { $false }
        $r.ok | Should -BeTrue
        $r.command | Should -Match ([regex]::Escape("claude --resume $script:sid") + '$')
        $r.command | Should -Not -Match 'Continue where you left off'
        $r.command | Should -Match 'CLAUDE_CONFIG_DIR'
        Test-Path (Join-Path (Get-AccountsRoot) "aiagent7\projects\C--work-app\$script:sid.jsonl") | Should -BeTrue
    }
    It 'reports no_transcript and no_cwd' {
        $r = Invoke-PrepareSwitch -SessionId '11111111-2222-3333-4444-555555555555' -Email 'a@b.c' -Label 'x' -Run $script:run -IsRunning { $false }
        $r.reason | Should -Be 'no_transcript'
        Write-Utf8 $script:src '{"cwd":"C:\\no\\such\\dir"}'
        (Invoke-PrepareSwitch -SessionId $script:sid -Email 'a@b.c' -Label 'x' -Run $script:run -IsRunning { $false }).reason | Should -Be 'no_cwd'
    }
    It 'never throws' {
        $r = Invoke-PrepareSwitch -SessionId $script:sid -Email 'a@b.c' -Label 'x' -Run { throw 'boom' } -IsRunning { throw 'boom' }
        $r.ok | Should -BeFalse
        $r.reason | Should -Be 'error'
    }
}

Describe 'New-ResumeScript -NoContinue' {
    It 'ends with claude --resume <sid> and has no prompt; the default keeps the prompt' {
        InModuleScope Switch -Parameters @{ sid = $script:sid } {
            param($sid)
            (New-ResumeScript -Cwd 'C:\work' -Folder 'C:\f' -SessionId $sid -NoContinue) | Should -Match ([regex]::Escape("claude --resume $sid") + '$')
            (New-ResumeScript -Cwd 'C:\work' -Folder 'C:\f' -SessionId $sid) | Should -Match 'Continue where you left off'
        }
    }
}
}
