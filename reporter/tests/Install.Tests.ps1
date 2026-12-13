BeforeAll {
    $script:reporter = Split-Path -Parent $PSScriptRoot

    # Runs install/uninstall in a real child powershell with the reporter home redirected into TestDrive.
    function script:Invoke-Installer {
        param([string]$Script, [string]$Home_, [string[]]$Arguments = @(), [hashtable]$Env = @{})
        $psi = New-Object Diagnostics.ProcessStartInfo
        $psi.FileName = 'powershell.exe'
        $psi.Arguments = ('-NoProfile -ExecutionPolicy Bypass -File "{0}" {1}' -f (Join-Path $script:reporter $Script), ($Arguments -join ' '))
        $psi.UseShellExecute = $false
        $psi.RedirectStandardInput = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.EnvironmentVariables['CLAUDE_MONITOR_HOME'] = $Home_
        # Never touch the real Task Scheduler: Register-/Unregister-SwitchTask only log their calls here.
        $psi.EnvironmentVariables['CLAUDE_MONITOR_SWITCH_TASK_LOG'] = ($Home_ + '.tasklog')
        # Not elevated unless a test says so (the tests may run in an administrator window).
        $psi.EnvironmentVariables['CLAUDE_MONITOR_FAKE_ELEVATED'] = '0'
        foreach ($k in $Env.Keys) { $psi.EnvironmentVariables[$k] = $Env[$k] }
        $p = [Diagnostics.Process]::Start($psi)
        $p.StandardInput.Close()
        $out = $p.StandardOutput.ReadToEnd()
        $err = $p.StandardError.ReadToEnd()
        $p.WaitForExit()
        [pscustomobject]@{ Out = $out; Err = $err; Code = $p.ExitCode }
    }

    function script:New-Env {
        $root = Join-Path $TestDrive ('env-' + [guid]::NewGuid().ToString('N'))
        $cfg = Join-Path $root 'claude'
        New-Item -ItemType Directory $cfg -Force | Out-Null
        [pscustomobject]@{ Home = (Join-Path $root 'home'); Cfg = $cfg; Settings = (Join-Path $cfg 'settings.json') }
    }

    function script:Install {
        param($E, [string[]]$Extra = @())
        Invoke-Installer 'install.ps1' $E.Home (@('-SupabaseUrl', 'http://127.0.0.1:9', '-AnonKey', 'anon', '-DeviceToken', 'cam_tok', '-ConfigDir', ('"' + $E.Cfg + '"'), '-Silent', '-SkipTestCall') + $Extra)
    }
    function script:Uninstall {
        param($E)
        Invoke-Installer 'uninstall.ps1' $E.Home @('-ConfigDir', ('"' + $E.Cfg + '"'))
    }
    function script:Task-Log { param($E) $f = $E.Home + '.tasklog'; if (Test-Path $f) { @(Get-Content $f) } else { @() } }
    function script:Read-Json { param($Path) Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json }
    # Re-runs install.ps1 with only the given arguments (update mode: values come from config.json).
    function script:Update {
        param($E, [string[]]$Arguments = @(), [hashtable]$Env = @{})
        Invoke-Installer 'install.ps1' $E.Home (@('-Silent', '-SkipTestCall') + $Arguments) -Env $Env
    }
    # A throwaway USERPROFILE, so a run without -ConfigDir can never touch the real %USERPROFILE%\.claude.
    function script:New-Profile {
        $p = Join-Path $TestDrive ('prof-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory $p -Force | Out-Null
        $p
    }
}

Describe 'install.ps1' {
    It 'creates settings.json with 5 hook events and a status line (refreshInterval 300)' {
        $e = New-Env
        (Install $e).Code | Should -Be 0
        $s = Read-Json $e.Settings
        $s.statusLine.type | Should -Be 'command'
        $s.statusLine.refreshInterval | Should -Be 300
        $fwd = $e.Home -replace '\\', '/'
        $s.statusLine.command | Should -Be ('powershell -NoProfile -ExecutionPolicy Bypass -File "' + $fwd + '/statusline.ps1"')
        $map = @{ SessionStart = 'session_start'; UserPromptSubmit = 'prompt'; Stop = 'stop'; StopFailure = 'stop_failure'; SessionEnd = 'session_end' }
        @($s.hooks.PSObject.Properties).Count | Should -Be 5
        foreach ($k in $map.Keys) {
            @($s.hooks.$k).Count | Should -Be 1
            $h = @($s.hooks.$k[0].hooks)[0]
            $h.type | Should -Be 'command'
            $h.timeout | Should -Be 10
            $h.command | Should -Be ('powershell -NoProfile -ExecutionPolicy Bypass -File "' + $fwd + '/hook.ps1" -Event ' + $map[$k])
        }
    }
    It 'copies the scripts and writes config.json without a BOM' {
        $e = New-Env
        Install $e | Out-Null
        foreach ($f in 'ClaudeMonitor.psm1', 'statusline.ps1', 'hook.ps1', 'send.ps1') { Test-Path (Join-Path $e.Home $f) | Should -BeTrue }
        $bytes = [IO.File]::ReadAllBytes((Join-Path $e.Home 'config.json'))
        ($bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB) | Should -BeFalse
        $c = Read-Json (Join-Path $e.Home 'config.json')
        $c.supabase_url | Should -Be 'http://127.0.0.1:9'
        $c.anon_key | Should -Be 'anon'
        $c.device_token | Should -Be 'cam_tok'
        $c.config_dir | Should -Be $e.Cfg
    }
    It 'restricts config.json to a single explicit entry for the current user' {
        $e = New-Env
        Install $e | Out-Null
        $acl = Get-Acl (Join-Path $e.Home 'config.json')
        $acl.AreAccessRulesProtected | Should -BeTrue
        @($acl.Access).Count | Should -Be 1
        $acl.Access[0].IdentityReference.Value | Should -Be ([Security.Principal.WindowsIdentity]::GetCurrent().Name)
    }
    It 'preserves unknown keys and existing hook groups' {
        $e = New-Env
        '{"model":"opus","hooks":{"Stop":[{"hooks":[{"type":"command","command":"echo hi"}]}]}}' | Set-Content $e.Settings
        (Install $e).Code | Should -Be 0
        $s = Read-Json $e.Settings
        $s.model | Should -Be 'opus'
        @($s.hooks.Stop).Count | Should -Be 2
        @($s.hooks.Stop | ForEach-Object { $_.hooks[0].command }) | Should -Contain 'echo hi'
        @($s.hooks.SessionStart).Count | Should -Be 1
        Test-Path ($e.Settings + '.claude-monitor.bak') | Should -BeTrue
    }
    It 'saves an existing status line as previous_statusline' {
        $e = New-Env
        '{"statusLine":{"type":"command","command":"my.cmd"}}' | Set-Content $e.Settings
        Install $e | Out-Null
        @((Read-Json (Join-Path $e.Home 'config.json')).config_dirs.PSObject.Properties)[0].Value.previous_statusline | Should -Be 'my.cmd'
        (Read-Json $e.Settings).statusLine.command | Should -Match 'statusline\.ps1'
    }
    It 're-install does not duplicate groups or overwrite previous_statusline' {
        $e = New-Env
        '{"statusLine":{"type":"command","command":"my.cmd"},"hooks":{"Stop":[{"hooks":[{"type":"command","command":"echo hi"}]}]}}' | Set-Content $e.Settings
        Install $e | Out-Null
        (Install $e).Code | Should -Be 0
        $s = Read-Json $e.Settings
        @($s.hooks.Stop).Count | Should -Be 2
        foreach ($k in 'SessionStart', 'UserPromptSubmit', 'StopFailure', 'SessionEnd') { @($s.hooks.$k).Count | Should -Be 1 }
        @((Read-Json (Join-Path $e.Home 'config.json')).config_dirs.PSObject.Properties)[0].Value.previous_statusline | Should -Be 'my.cmd'
    }
    It 'aborts and changes nothing when settings.json is not valid JSON' {
        $e = New-Env
        '{ not json' | Set-Content $e.Settings
        $before = Get-Content $e.Settings -Raw
        $r = Install $e
        $r.Code | Should -Not -Be 0
        ($r.Out + $r.Err) | Should -Match 'not valid JSON'
        (Get-Content $e.Settings -Raw) | Should -Be $before
        Test-Path (Join-Path $e.Home 'config.json') | Should -BeFalse
        Test-Path ($e.Settings + '.claude-monitor.bak') | Should -BeFalse
    }
    It 'config.json is never written before its ACL is restricted (restricted on re-install too)' {
        $e = New-Env
        Install $e | Out-Null
        Install $e | Out-Null
        @((Get-Acl (Join-Path $e.Home 'config.json')).Access).Count | Should -Be 1
    }
    It 'does not rewrite settings.json when nothing changes' {
        $e = New-Env
        Install $e | Out-Null
        $f = Get-Item $e.Settings
        $f.LastWriteTimeUtc = [datetime]'2020-01-01'
        Install $e | Out-Null
        (Get-Item $e.Settings).LastWriteTimeUtc | Should -Be ([datetime]'2020-01-01')
    }
    It 'completes with a warning when the test call cannot reach the server' {
        $e = New-Env
        $r = Invoke-Installer 'install.ps1' $e.Home @('-SupabaseUrl', 'http://127.0.0.1:9', '-AnonKey', 'anon', '-DeviceToken', 'cam_tok', '-ConfigDir', ('"' + $e.Cfg + '"'), '-Silent')
        $r.Code | Should -Be 0
        ($r.Out + $r.Err) | Should -Match 'Test call failed'
        Test-Path (Join-Path $e.Home 'config.json') | Should -BeTrue
        (Read-Json $e.Settings).statusLine.refreshInterval | Should -Be 300
    }
    It 'sends a test call payload that satisfies the contract (session id, event, account)' {
        $e = New-Env
        '{"oauthAccount":{"emailAddress":"a@b.c","accountUuid":"u-9"}}' | Set-Content (Join-Path $e.Cfg '.claude.json')
        $port = Get-Random -Minimum 20000 -Maximum 60000
        $l = New-Object Net.HttpListener
        $l.Prefixes.Add("http://127.0.0.1:$port/")
        $l.Start()
        $ctx = $l.GetContextAsync()
        try {
            $r = Invoke-Installer 'install.ps1' $e.Home @('-SupabaseUrl', "http://127.0.0.1:$port", '-AnonKey', 'anon', '-DeviceToken', 'cam_tok', '-ConfigDir', ('"' + $e.Cfg + '"'), '-Silent')
            $ctx.Wait(5000) | Should -BeTrue
            $c = $ctx.Result
            $body = (New-Object IO.StreamReader($c.Request.InputStream, [Text.Encoding]::UTF8)).ReadToEnd() | ConvertFrom-Json
            $c.Response.OutputStream.Close()
        } finally { $l.Stop() }
        $body.p_token | Should -Be 'cam_tok'
        $body.p_payload.event | Should -Be 'session_start'
        $body.p_payload.session.id | Should -Match '^install-test-'
        $body.p_payload.account.email | Should -Be 'a@b.c'
        $r.Code | Should -Be 0
    }
    It 'keeps the previous status line of each config folder' {
        $a = New-Env
        $b = [pscustomobject]@{ Home = $a.Home; Cfg = (Join-Path (Split-Path $a.Cfg) 'claude-b'); Settings = $null }
        New-Item -ItemType Directory $b.Cfg | Out-Null
        $b.Settings = Join-Path $b.Cfg 'settings.json'
        '{"statusLine":{"type":"command","command":"a.cmd"}}' | Set-Content $a.Settings
        '{"statusLine":{"type":"command","command":"b.cmd"}}' | Set-Content $b.Settings
        (Install $a).Code | Should -Be 0
        (Install $b).Code | Should -Be 0
        $c = Read-Json (Join-Path $a.Home 'config.json')
        @($c.config_dirs.PSObject.Properties).Count | Should -Be 2
        @($c.config_dirs.PSObject.Properties | ForEach-Object { $_.Value.previous_statusline }) | Should -Be @('a.cmd', 'b.cmd')
        (Uninstall $a).Code | Should -Be 0
        (Read-Json $a.Settings).statusLine.command | Should -Be 'a.cmd'
        Test-Path (Join-Path $a.Home 'statusline.ps1') | Should -BeTrue
        (Read-Json $b.Settings).statusLine.command | Should -Match 'statusline\.ps1'
        (Uninstall $b).Code | Should -Be 0
        (Read-Json $b.Settings).statusLine.command | Should -Be 'b.cmd'
        Test-Path $a.Home | Should -BeFalse
    }
    It 'migrates a legacy single-folder config.json on re-install' {
        $e = New-Env
        '{"statusLine":{"type":"command","command":"my.cmd"}}' | Set-Content $e.Settings
        (Install $e).Code | Should -Be 0
        $legacy = [ordered]@{ supabase_url = 'http://127.0.0.1:9'; anon_key = 'anon'; device_token = 'cam_tok'; config_dir = $e.Cfg
            previous_statusline = 'my.cmd'; previous_statusline_object = [pscustomobject]@{ type = 'command'; command = 'my.cmd' } }
        [IO.File]::WriteAllText((Join-Path $e.Home 'config.json'), ($legacy | ConvertTo-Json -Depth 5))
        (Install $e).Code | Should -Be 0
        (Uninstall $e).Code | Should -Be 0
        (Read-Json $e.Settings).statusLine.command | Should -Be 'my.cmd'
    }
    It 'copies notify.ps1 and writes the /notify-joe command with the reporter home path' {
        $e = New-Env
        (Install $e).Code | Should -Be 0
        Test-Path (Join-Path $e.Home 'notify.ps1') | Should -BeTrue
        $md = Join-Path $e.Cfg 'commands\notify-joe.md'
        Test-Path $md | Should -BeTrue
        $bytes = [IO.File]::ReadAllBytes($md)
        ($bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB) | Should -BeFalse
        $t = [IO.File]::ReadAllText($md, [Text.Encoding]::UTF8)
        $fwd = $e.Home -replace '\\', '/'
        $t | Should -Match '^---\r?\ndescription: Notify Joe \(the monitor owner\) on Telegram and the dashboard, now or when a condition becomes true\r?\nargument-hint: \[when <condition>:\] \[<message>\]\r?\n---'
        $t.Contains('powershell -NoProfile -ExecutionPolicy Bypass -File "' + $fwd + '/notify.ps1" -Message ') | Should -BeTrue
        $t.Contains('$ARGUMENTS') | Should -BeTrue
        $t.Contains('{{REPORTER_HOME}}') | Should -BeFalse
    }
    It 'overwrites its own command file on re-install and keeps other commands' {
        $e = New-Env
        $cmds = Join-Path $e.Cfg 'commands'
        New-Item -ItemType Directory $cmds | Out-Null
        'mine' | Set-Content (Join-Path $cmds 'other.md')
        'stale' | Set-Content (Join-Path $cmds 'notify-joe.md')
        (Install $e).Code | Should -Be 0
        (Get-Content (Join-Path $cmds 'notify-joe.md') -Raw) | Should -Match 'notify\.ps1'
        (Get-Content (Join-Path $cmds 'other.md') -Raw).Trim() | Should -Be 'mine'
    }
    It 'fails in -Silent mode when a value is missing' {
        $e = New-Env
        $r = Invoke-Installer 'install.ps1' $e.Home @('-SupabaseUrl', 'http://x', '-ConfigDir', ('"' + $e.Cfg + '"'), '-Silent', '-SkipTestCall')
        $r.Code | Should -Not -Be 0
        Test-Path $e.Settings | Should -BeFalse
    }
    It 'refuses to run as administrator and changes nothing' {
        $e = New-Env
        $r = Invoke-Installer 'install.ps1' $e.Home @('-SupabaseUrl', 'http://127.0.0.1:9', '-AnonKey', 'anon', '-DeviceToken', 'cam_tok', '-ConfigDir', ('"' + $e.Cfg + '"'), '-Silent', '-SkipTestCall') -Env @{ CLAUDE_MONITOR_FAKE_ELEVATED = '1' }
        $r.Code | Should -Be 1
        $r.Err | Should -Match 'Do not run the install as administrator'
        Test-Path $e.Settings | Should -BeFalse
        Test-Path $e.Home | Should -BeFalse
    }
    It 'runs as administrator with -AllowAdmin' {
        $e = New-Env
        (Invoke-Installer 'install.ps1' $e.Home @('-SupabaseUrl', 'http://127.0.0.1:9', '-AnonKey', 'anon', '-DeviceToken', 'cam_tok', '-ConfigDir', ('"' + $e.Cfg + '"'), '-Silent', '-SkipTestCall', '-AllowAdmin') -Env @{ CLAUDE_MONITOR_FAKE_ELEVATED = '1' }).Code | Should -Be 0
        Test-Path $e.Settings | Should -BeTrue
    }
}

Describe 'install.ps1 update mode' {
    It 'reuses the saved values when re-run with no values (a)' {
        $e = New-Env
        (Install $e).Code | Should -Be 0
        Remove-Item (Join-Path $e.Cfg 'commands\notify-joe.md')
        $r = Update $e @('-ConfigDir', ('"' + $e.Cfg + '"'))
        $r.Code | Should -Be 0
        $r.Out | Should -Match ([regex]::Escape('Update mode: reusing saved Supabase URL, anon key and device token from ' + (Join-Path $e.Home 'config.json')))
        ($r.Out + $r.Err) | Should -Not -Match 'cam_tok'
        $c = Read-Json (Join-Path $e.Home 'config.json')
        $c.supabase_url | Should -Be 'http://127.0.0.1:9'
        $c.anon_key | Should -Be 'anon'
        $c.device_token | Should -Be 'cam_tok'
        Test-Path (Join-Path $e.Cfg 'commands\notify-joe.md') | Should -BeTrue
    }
    It 'an explicit value wins per field (b)' {
        $e = New-Env
        (Install $e).Code | Should -Be 0
        $r = Update $e @('-DeviceToken', 'cam_new', '-ConfigDir', ('"' + $e.Cfg + '"'))
        $r.Code | Should -Be 0
        ($r.Out + $r.Err) | Should -Not -Match 'cam_new'
        $c = Read-Json (Join-Path $e.Home 'config.json')
        $c.supabase_url | Should -Be 'http://127.0.0.1:9'
        $c.anon_key | Should -Be 'anon'
        $c.device_token | Should -Be 'cam_new'
    }
    It 'still asks for -SupabaseUrl when there is no saved config (c)' {
        $e = New-Env
        $r = Update $e @('-ConfigDir', ('"' + $e.Cfg + '"'))
        $r.Code | Should -Be 1
        $r.Err | Should -Match 'Missing -SupabaseUrl'
        Test-Path $e.Settings | Should -BeFalse
    }
    It 'stops and changes nothing when the saved config.json cannot be read (d)' {
        $e = New-Env
        (Install $e).Code | Should -Be 0
        $cfgFile = Join-Path $e.Home 'config.json'
        [IO.File]::WriteAllText($cfgFile, '{ not json')
        $before = [IO.File]::ReadAllBytes($e.Settings)
        $r = Update $e @('-ConfigDir', ('"' + $e.Cfg + '"'))
        $r.Code | Should -Be 1
        $r.Err | Should -Match 'Missing -SupabaseUrl'
        $r.Err | Should -Match 'could not be read'
        [Convert]::ToBase64String([IO.File]::ReadAllBytes($e.Settings)) | Should -Be ([Convert]::ToBase64String($before))
        [IO.File]::ReadAllText($cfgFile) | Should -Be '{ not json'
    }
    It 'without -ConfigDir updates the one saved folder, not the default one (e)' {
        $e = New-Env
        $prof = New-Profile
        (Invoke-Installer 'install.ps1' $e.Home @('-SupabaseUrl', 'http://127.0.0.1:9', '-AnonKey', 'anon', '-DeviceToken', 'cam_tok', '-ConfigDir', ('"' + $e.Cfg + '"'), '-Silent', '-SkipTestCall') -Env @{ USERPROFILE = $prof }).Code | Should -Be 0
        Remove-Item (Join-Path $e.Cfg 'commands\notify-joe.md')
        $r = Update $e -Env @{ USERPROFILE = $prof }
        $r.Code | Should -Be 0
        Test-Path (Join-Path $prof '.claude') | Should -BeFalse
        Test-Path (Join-Path $e.Cfg 'commands\notify-joe.md') | Should -BeTrue
        @((Read-Json (Join-Path $e.Home 'config.json')).config_dirs.PSObject.Properties).Count | Should -Be 1
    }
    It 'keeps every saved folder, and without -ConfigDir stops when there are several (f)' {
        $a = New-Env
        $b = [pscustomobject]@{ Home = $a.Home; Cfg = (Join-Path (Split-Path $a.Cfg) 'claude-b'); Settings = $null }
        New-Item -ItemType Directory $b.Cfg | Out-Null
        $b.Settings = Join-Path $b.Cfg 'settings.json'
        $prof = New-Profile
        (Install $a).Code | Should -Be 0
        (Install $b).Code | Should -Be 0
        (Update $a @('-ConfigDir', ('"' + $a.Cfg + '"')) -Env @{ USERPROFILE = $prof }).Code | Should -Be 0
        $cfgFile = Join-Path $a.Home 'config.json'
        @((Read-Json $cfgFile).config_dirs.PSObject.Properties).Count | Should -Be 2
        $before = [IO.File]::ReadAllText($cfgFile)
        $r = Update $a -Env @{ USERPROFILE = $prof }
        $r.Code | Should -Be 1
        $r.Err | Should -Match ([regex]::Escape($a.Cfg))
        $r.Err | Should -Match ([regex]::Escape($b.Cfg))
        $r.Err | Should -Match '-ConfigDir'
        [IO.File]::ReadAllText($cfgFile) | Should -Be $before
        Test-Path (Join-Path $prof '.claude') | Should -BeFalse
    }
}

Describe 'uninstall.ps1' {
    It 'works from the copy in the reporter home and deletes that home' {
        $e = New-Env
        Install $e | Out-Null
        foreach ($f in 'uninstall.ps1', 'SettingsHelpers.ps1') { Test-Path (Join-Path $e.Home $f) | Should -BeTrue }
        $psi = New-Object Diagnostics.ProcessStartInfo
        $psi.FileName = 'powershell.exe'
        $psi.Arguments = ('-NoProfile -ExecutionPolicy Bypass -File "{0}" -ConfigDir "{1}"' -f (Join-Path $e.Home 'uninstall.ps1'), $e.Cfg)
        $psi.UseShellExecute = $false
        $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
        $psi.EnvironmentVariables['CLAUDE_MONITOR_HOME'] = $e.Home
        # Never touch the real Task Scheduler (this test once removed the developer's real task).
        $psi.EnvironmentVariables['CLAUDE_MONITOR_SWITCH_TASK_LOG'] = ($e.Home + '.tasklog')
        $p = [Diagnostics.Process]::Start($psi)
        $p.StandardOutput.ReadToEnd() | Out-Null; $p.StandardError.ReadToEnd() | Out-Null
        $p.WaitForExit()
        $p.ExitCode | Should -Be 0
        Test-Path $e.Home | Should -BeFalse
        Get-Content ($e.Home + '.tasklog') | Should -Contain 'unregister'
        (Read-Json $e.Settings).PSObject.Properties['hooks'] | Should -BeNullOrEmpty
    }
    It 'restores the previous status line verbatim, including extra fields' {
        $e = New-Env
        '{"statusLine":{"type":"command","command":"my.cmd","padding":2}}' | Set-Content $e.Settings
        Install $e | Out-Null
        Uninstall $e | Out-Null
        $sl = (Read-Json $e.Settings).statusLine
        $sl.command | Should -Be 'my.cmd'
        $sl.padding | Should -Be 2
    }
    It 'leaves a foreign status line alone and does not reformat an unchanged file' {
        $e = New-Env
        Install $e | Out-Null
        Remove-Item (Join-Path $e.Home 'config.json')
        $text = '{"statusLine":{"type":"command","command":"theirs.cmd"},   "a":1}'
        $text | Set-Content $e.Settings
        (Uninstall $e).Code | Should -Be 0
        (Get-Content $e.Settings -Raw).Trim() | Should -Be $text
    }
    It 'removes our status line with a warning when config.json is missing' {
        $e = New-Env
        Install $e | Out-Null
        Remove-Item (Join-Path $e.Home 'config.json')
        $r = Uninstall $e
        $r.Code | Should -Be 0
        (Read-Json $e.Settings).PSObject.Properties['statusLine'] | Should -BeNullOrEmpty
    }
    It 'restores the original settings and removes the home' {
        $e = New-Env
        $orig = '{"model":"opus","statusLine":{"type":"command","command":"my.cmd"},"hooks":{"Stop":[{"hooks":[{"type":"command","command":"echo hi"}]}]}}'
        $orig | Set-Content $e.Settings
        Install $e | Out-Null
        (Uninstall $e).Code | Should -Be 0
        $now = (Get-Content $e.Settings -Raw | ConvertFrom-Json | ConvertTo-Json -Depth 20 -Compress)
        $now | Should -Be ($orig | ConvertFrom-Json | ConvertTo-Json -Depth 20 -Compress)
        Test-Path $e.Home | Should -BeFalse
    }
    It 'removes the /notify-joe command of the folder being uninstalled only' {
        $a = New-Env
        $b = [pscustomobject]@{ Home = $a.Home; Cfg = (Join-Path (Split-Path $a.Cfg) 'claude-b'); Settings = $null }
        New-Item -ItemType Directory $b.Cfg | Out-Null
        (Install $a).Code | Should -Be 0
        (Install $b).Code | Should -Be 0
        'mine' | Set-Content (Join-Path $a.Cfg 'commands\other.md')
        (Uninstall $a).Code | Should -Be 0
        Test-Path (Join-Path $a.Cfg 'commands\notify-joe.md') | Should -BeFalse
        Test-Path (Join-Path $a.Cfg 'commands\other.md') | Should -BeTrue
        Test-Path (Join-Path $b.Cfg 'commands\notify-joe.md') | Should -BeTrue
        (Uninstall $b).Code | Should -Be 0
        Test-Path (Join-Path $b.Cfg 'commands\notify-joe.md') | Should -BeFalse
    }
    It 'removes statusLine and hooks when there was no previous status line' {
        $e = New-Env
        '{"model":"opus"}' | Set-Content $e.Settings
        Install $e | Out-Null
        Uninstall $e | Out-Null
        $s = Read-Json $e.Settings
        $s.model | Should -Be 'opus'
        $s.PSObject.Properties['statusLine'] | Should -BeNullOrEmpty
        $s.PSObject.Properties['hooks'] | Should -BeNullOrEmpty
    }
}

Describe 'switch task' {
    It 'install copies the switch files and registers the task once with the vbs path' {
        $e = New-Env
        (Install $e).Code | Should -Be 0
        foreach ($f in 'switch.ps1', 'switch-launch.vbs', 'Switch.psm1', 'Messages.psm1', 'message-window.ps1', 'Update.psm1') { Test-Path (Join-Path $e.Home $f) | Should -BeTrue }
        Task-Log $e | Should -Be @('register ' + (Join-Path $e.Home 'switch-launch.vbs'))
        $r = Install $e
        $r.Out | Should -Match 'Scheduled task skipped \(test log mode\)\.'
        $r.Out | Should -Not -Match 'Registered the scheduled task'
    }
    It 'update mode registers the task again' {
        $e = New-Env
        (Install $e).Code | Should -Be 0
        (Update $e @('-ConfigDir', ('"' + $e.Cfg + '"'))).Code | Should -Be 0
        @(Task-Log $e).Count | Should -Be 2
    }
    It 'a failing task registration warns, still makes the test call and exits 0' {
        $e = New-Env
        # A folder as the task log path makes Register-SwitchTask throw.
        $bad = Join-Path $TestDrive ('tasklog-dir-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory $bad -Force | Out-Null
        $r = Invoke-Installer 'install.ps1' $e.Home @('-SupabaseUrl', 'http://127.0.0.1:9', '-AnonKey', 'anon', '-DeviceToken', 'cam_tok', '-ConfigDir', ('"' + $e.Cfg + '"'), '-Silent') -Env @{ CLAUDE_MONITOR_SWITCH_TASK_LOG = $bad }
        $r.Code | Should -Be 0
        ($r.Out + $r.Err) | Should -Match 'Warning: could not create the switch task \(switching will not work on this PC\): \S'
        ($r.Out + $r.Err) | Should -Match 'Test call failed'
        ($r.Out + $r.Err) | Should -Not -Match 'Install failed'
        (Read-Json $e.Settings).statusLine.refreshInterval | Should -Be 300
    }
    It '-SkipSwitchTask copies the files but does not register' {
        $e = New-Env
        (Install $e @('-SkipSwitchTask')).Code | Should -Be 0
        Test-Path (Join-Path $e.Home 'switch.ps1') | Should -BeTrue
        Task-Log $e | Should -BeNullOrEmpty
    }
    It 'update without -ConfigDir ignores account folders the runner registered' {
        $e = New-Env
        $prof = New-Profile
        (Invoke-Installer 'install.ps1' $e.Home @('-SupabaseUrl', 'http://127.0.0.1:9', '-AnonKey', 'anon', '-DeviceToken', 'cam_tok', '-ConfigDir', ('"' + $e.Cfg + '"'), '-Silent', '-SkipTestCall') -Env @{ USERPROFILE = $prof }).Code | Should -Be 0
        $acct = Join-Path (Join-Path $prof '.claude-accounts') 'aiagent7'
        $cfgFile = Join-Path $e.Home 'config.json'
        $c = Read-Json $cfgFile
        $c.config_dirs | Add-Member -NotePropertyName 'k' -NotePropertyValue ([pscustomobject]@{ config_dir = $acct }) -Force
        [IO.File]::WriteAllText($cfgFile, ($c | ConvertTo-Json -Depth 10))
        $r = Update $e -Env @{ USERPROFILE = $prof }
        $r.Code | Should -Be 0
        $r.Err | Should -BeNullOrEmpty
        @((Read-Json $cfgFile).config_dirs.PSObject.Properties).Count | Should -Be 2
    }
    It 'uninstall unregisters the task, drops account folder entries and keeps .claude-accounts' {
        $e = New-Env
        $prof = New-Profile
        (Invoke-Installer 'install.ps1' $e.Home @('-SupabaseUrl', 'http://127.0.0.1:9', '-AnonKey', 'anon', '-DeviceToken', 'cam_tok', '-ConfigDir', ('"' + $e.Cfg + '"'), '-Silent', '-SkipTestCall') -Env @{ USERPROFILE = $prof }).Code | Should -Be 0
        $acct = Join-Path (Join-Path $prof '.claude-accounts') 'aiagent7'
        New-Item -ItemType Directory $acct -Force | Out-Null
        'keep' | Set-Content (Join-Path $acct 'marker.txt')
        $cfgFile = Join-Path $e.Home 'config.json'
        $c = Read-Json $cfgFile
        $c.config_dirs | Add-Member -NotePropertyName 'k' -NotePropertyValue ([pscustomobject]@{ config_dir = $acct }) -Force
        [IO.File]::WriteAllText($cfgFile, ($c | ConvertTo-Json -Depth 10))
        $r = Invoke-Installer 'uninstall.ps1' $e.Home @('-ConfigDir', ('"' + $e.Cfg + '"')) -Env @{ USERPROFILE = $prof }
        $r.Code | Should -Be 0
        Task-Log $e | Should -Contain 'unregister'
        $r.Out | Should -Match 'Scheduled task skipped \(test log mode\)\.'
        $r.Out | Should -Not -Match 'Removed the scheduled task'
        Test-Path $e.Home | Should -BeFalse
        Test-Path (Join-Path $acct 'marker.txt') | Should -BeTrue
    }
    It 'uninstalling one of two normal folders keeps the account folder entries' {
        $a = New-Env
        $b = [pscustomobject]@{ Home = $a.Home; Cfg = (Join-Path (Split-Path $a.Cfg) 'claude-b'); Settings = $null }
        New-Item -ItemType Directory $b.Cfg | Out-Null
        $prof = New-Profile
        foreach ($x in $a, $b) {
            (Invoke-Installer 'install.ps1' $x.Home @('-SupabaseUrl', 'http://127.0.0.1:9', '-AnonKey', 'anon', '-DeviceToken', 'cam_tok', '-ConfigDir', ('"' + $x.Cfg + '"'), '-Silent', '-SkipTestCall') -Env @{ USERPROFILE = $prof }).Code | Should -Be 0
        }
        $acct = Join-Path (Join-Path $prof '.claude-accounts') 'aiagent7'
        $cfgFile = Join-Path $a.Home 'config.json'
        $c = Read-Json $cfgFile
        $c.config_dirs | Add-Member -NotePropertyName 'k' -NotePropertyValue ([pscustomobject]@{ config_dir = $acct }) -Force
        [IO.File]::WriteAllText($cfgFile, ($c | ConvertTo-Json -Depth 10))
        (Invoke-Installer 'uninstall.ps1' $a.Home @('-ConfigDir', ('"' + $a.Cfg + '"')) -Env @{ USERPROFILE = $prof }).Code | Should -Be 0
        $left = @((Read-Json $cfgFile).config_dirs.PSObject.Properties | ForEach-Object { $_.Value.config_dir })
        $left | Should -Contain $acct
        $left | Should -Contain $b.Cfg
        $left.Count | Should -Be 2
        (Read-Json $cfgFile).config_dir | Should -Be $b.Cfg
        (Invoke-Installer 'uninstall.ps1' $a.Home @('-ConfigDir', ('"' + $b.Cfg + '"')) -Env @{ USERPROFILE = $prof }).Code | Should -Be 0
        Test-Path $a.Home | Should -BeFalse
        Task-Log $a | Should -Contain 'unregister'
    }
    It 'uninstalling one of two normal folders keeps the task' {
        $a = New-Env
        $b = [pscustomobject]@{ Home = $a.Home; Cfg = (Join-Path (Split-Path $a.Cfg) 'claude-b'); Settings = $null }
        New-Item -ItemType Directory $b.Cfg | Out-Null
        (Install $a).Code | Should -Be 0
        (Install $b).Code | Should -Be 0
        (Uninstall $a).Code | Should -Be 0
        Task-Log $a | Should -Not -Contain 'unregister'
        (Uninstall $b).Code | Should -Be 0
        Task-Log $a | Should -Contain 'unregister'
    }
}

Describe 'Register-SwitchTask' {
    BeforeAll { . (Join-Path $script:reporter 'SettingsHelpers.ps1') }
    It 'builds a per-user interactive task that runs every minute and does not touch Task Scheduler in the test' {
        $env:CLAUDE_MONITOR_SWITCH_TASK_LOG = $null
        $script:calls = [System.Collections.Generic.List[string]]::new()
        Mock Register-ScheduledTask { $script:calls.Add('register') }
        Mock Start-ScheduledTask { $script:calls.Add('start:' + $TaskName) }
        Register-SwitchTask 'C:\h\switch-launch.vbs'
        Should -Invoke Register-ScheduledTask -Times 1 -Exactly -ParameterFilter {
            $TaskName -eq 'ClaudeMonitor switch' -and $Force -and
            $Action.Execute -eq 'wscript.exe' -and $Action.Arguments -eq '"C:\h\switch-launch.vbs"' -and
            @($Trigger).Count -eq 2 -and
            # One repeating trigger (a time trigger repeating every minute, indefinitely): one run a minute.
            @($Trigger | Where-Object { $_.Repetition.Interval }).Count -eq 1 -and
            @($Trigger | Where-Object { $_.CimClass.CimClassName -eq 'MSFT_TaskTimeTrigger' -and $_.Repetition.Interval -eq 'PT1M' -and [string]::IsNullOrEmpty($_.Repetition.Duration) }).Count -eq 1 -and
            # The logon trigger only ensures a run at logon.
            @($Trigger | Where-Object { $_.CimClass.CimClassName -eq 'MSFT_TaskLogonTrigger' -and [string]::IsNullOrEmpty($_.Repetition.Interval) }).Count -eq 1 -and
            $Principal.LogonType -eq 'Interactive' -and
            $Settings.MultipleInstances -eq 'IgnoreNew' -and $Settings.DisallowStartIfOnBatteries -eq $false -and
            $Settings.StopIfGoingOnBatteries -eq $false -and $Settings.ExecutionTimeLimit -eq 'PT10M'
        }
        # Started right away (the logon trigger alone would wait for the next logon), after registering.
        $script:calls | Should -Be @('register', 'start:ClaudeMonitor switch')
    }
}
