BeforeAll {
    $script:reporter = Split-Path -Parent $PSScriptRoot

    # Runs install/uninstall in a real child powershell with the reporter home redirected into TestDrive.
    function script:Invoke-Installer {
        param([string]$Script, [string]$Home_, [string[]]$Arguments = @())
        $psi = New-Object Diagnostics.ProcessStartInfo
        $psi.FileName = 'powershell.exe'
        $psi.Arguments = ('-NoProfile -ExecutionPolicy Bypass -File "{0}" {1}' -f (Join-Path $script:reporter $Script), ($Arguments -join ' '))
        $psi.UseShellExecute = $false
        $psi.RedirectStandardInput = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.EnvironmentVariables['CLAUDE_MONITOR_HOME'] = $Home_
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
    function script:Read-Json { param($Path) Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json }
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
        (Read-Json (Join-Path $e.Home 'config.json')).previous_statusline | Should -Be 'my.cmd'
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
        (Read-Json (Join-Path $e.Home 'config.json')).previous_statusline | Should -Be 'my.cmd'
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
    It 'fails in -Silent mode when a value is missing' {
        $e = New-Env
        $r = Invoke-Installer 'install.ps1' $e.Home @('-SupabaseUrl', 'http://x', '-ConfigDir', ('"' + $e.Cfg + '"'), '-Silent', '-SkipTestCall')
        $r.Code | Should -Not -Be 0
        Test-Path $e.Settings | Should -BeFalse
    }
}

Describe 'uninstall.ps1' {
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
