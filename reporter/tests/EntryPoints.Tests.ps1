BeforeAll {
    $script:reporter = Split-Path -Parent $PSScriptRoot
    $script:fixtureText = Get-Content (Join-Path $PSScriptRoot 'fixtures\statusline.json') -Raw -Encoding UTF8

    # Runs a reporter script in a real child powershell (as Claude Code would), feeding stdin.
    # CLAUDE_MONITOR_NO_SPAWN stands in for mocking Start-Process: the payload is queued but
    # the detached sender is not launched.
    function script:Invoke-Script {
        param([string]$Script, [string[]]$Arguments = @(), [string]$Stdin = '', [hashtable]$Env = @{})
        $psi = New-Object Diagnostics.ProcessStartInfo
        $psi.FileName = 'powershell.exe'
        $psi.Arguments = ('-NoProfile -ExecutionPolicy Bypass -File "{0}" {1}' -f (Join-Path $script:reporter $Script), ($Arguments -join ' '))
        $psi.UseShellExecute = $false
        $psi.RedirectStandardInput = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
        $psi.EnvironmentVariables['CLAUDE_MONITOR_NO_SPAWN'] = '1'
        # Claude Code sets these for its children; start from a clean slate, then apply -Env.
        foreach ($k in 'CLAUDE_CONFIG_DIR', 'CLAUDE_PROJECT_DIR') { $psi.EnvironmentVariables.Remove($k) }
        foreach ($k in $Env.Keys) { $psi.EnvironmentVariables[$k] = $Env[$k] }
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $p = [Diagnostics.Process]::Start($psi)
        $bytes = [Text.Encoding]::UTF8.GetBytes($Stdin)
        $p.StandardInput.BaseStream.Write($bytes, 0, $bytes.Length)
        $p.StandardInput.Close()
        $out = $p.StandardOutput.ReadToEnd()
        $err = $p.StandardError.ReadToEnd()
        $p.WaitForExit()
        [pscustomobject]@{ Out = $out; Err = $err; Code = $p.ExitCode; Ms = $sw.ElapsedMilliseconds }
    }

    function script:New-TestHome {
        param([hashtable]$Config = @{})
        $h = Join-Path $TestDrive ('home-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory $h -Force | Out-Null
        $cfgDir = Join-Path $h 'claudecfg'
        New-Item -ItemType Directory $cfgDir -Force | Out-Null
        '{"oauthAccount":{"emailAddress":"alice@example.com","accountUuid":"u-1"}}' | Set-Content (Join-Path $cfgDir '.claude.json')
        $c = @{ supabase_url = 'http://127.0.0.1:9'; anon_key = 'anon'; device_token = 'tok'; config_dir = $cfgDir; previous_statusline = $null }
        foreach ($k in $Config.Keys) { $c[$k] = $Config[$k] }
        $c | ConvertTo-Json | Set-Content (Join-Path $h 'config.json') -Encoding UTF8
        $env:CLAUDE_MONITOR_HOME = $h
        return $h
    }
}

AfterAll { Remove-Item Env:\CLAUDE_MONITOR_HOME -ErrorAction SilentlyContinue }

Describe 'statusline.ps1' {
    It 'prints the usage line and queues one outbox file' {
        $h = New-TestHome
        $r = Invoke-Script 'statusline.ps1' -Stdin $script:fixtureText
        $r.Code | Should -Be 0
        $r.Out | Should -Match 'alice'
        $r.Out | Should -Match ('week 34% ' + [char]0x00B7 + ' 5h 19%')
        @(Get-ChildItem (Join-Path $h 'outbox') -Filter *.json).Count | Should -Be 1
        $p = Get-Content (Get-ChildItem (Join-Path $h 'outbox') -Filter *.json)[0].FullName -Raw | ConvertFrom-Json
        $p.event | Should -Be 'status'
    }
    It 'prints the previous status line output and still queues' {
        $h = New-TestHome @{ previous_statusline = 'cmd /c echo OLD' }
        $r = Invoke-Script 'statusline.ps1' -Stdin $script:fixtureText
        $r.Code | Should -Be 0
        $r.Out.Trim() | Should -Be 'OLD'
        @(Get-ChildItem (Join-Path $h 'outbox') -Filter *.json).Count | Should -Be 1
    }
    It 'runs a previous status line given as a quoted path with spaces and an argument' {
        $dir = Join-Path $TestDrive 'dir with space'
        New-Item -ItemType Directory $dir | Out-Null
        $cmd = Join-Path $dir 'prev.cmd'
        "@echo off`r`necho PREV-%1" | Set-Content $cmd -Encoding ASCII
        $h = New-TestHome @{ previous_statusline = ('"' + $cmd + '" ARG') }
        $r = Invoke-Script 'statusline.ps1' -Stdin $script:fixtureText
        $r.Code | Should -Be 0
        $r.Out.Trim() | Should -Be 'PREV-ARG'
        @(Get-ChildItem (Join-Path $h 'outbox') -Filter *.json).Count | Should -Be 1
    }
    It 'uses the account and previous status line of CLAUDE_CONFIG_DIR' {
        $h = New-TestHome
        $other = Join-Path $h 'second cfg'
        New-Item -ItemType Directory $other | Out-Null
        '{"oauthAccount":{"emailAddress":"bob@example.com","accountUuid":"u-2"}}' | Set-Content (Join-Path $other '.claude.json')
        $cfg = Get-Content (Join-Path $h 'config.json') -Raw | ConvertFrom-Json
        $map = [ordered]@{}
        $map[$cfg.config_dir.TrimEnd('\').ToLowerInvariant()] = @{ config_dir = $cfg.config_dir; previous_statusline = 'cmd /c echo FIRST' }
        $map[$other.ToLowerInvariant()] = @{ config_dir = $other; previous_statusline = 'cmd /c echo SECOND' }
        $cfg | Add-Member -NotePropertyName config_dirs -NotePropertyValue $map
        $cfg | ConvertTo-Json -Depth 5 | Set-Content (Join-Path $h 'config.json') -Encoding UTF8
        $r = Invoke-Script 'statusline.ps1' -Stdin $script:fixtureText -Env @{ CLAUDE_CONFIG_DIR = $other }
        $r.Out.Trim() | Should -Be 'SECOND'
        $p = Get-Content (Get-ChildItem (Join-Path $h 'outbox') -Filter *.json)[0].FullName -Raw | ConvertFrom-Json
        $p.account.email | Should -Be 'bob@example.com'
    }
    It 'prints a fallback and exits 0 on garbage input' {
        New-TestHome | Out-Null
        $r = Invoke-Script 'statusline.ps1' -Stdin 'not json'
        $r.Code | Should -Be 0
        $r.Out.Trim() | Should -Not -BeNullOrEmpty
    }
    It 'finishes in under 1500 ms' {
        New-TestHome | Out-Null
        (Invoke-Script 'statusline.ps1' -Stdin $script:fixtureText).Ms | Should -BeLessThan 1500
    }
}

Describe 'hook.ps1' {
    It 'queues a prompt payload with no usage and prints nothing' {
        $h = New-TestHome
        $r = Invoke-Script 'hook.ps1' -Arguments '-Event','prompt' -Stdin '{"session_id":"s1","cwd":"D:\\x\\proj"}'
        $r.Code | Should -Be 0
        $r.Out | Should -BeNullOrEmpty
        $f = @(Get-ChildItem (Join-Path $h 'outbox') -Filter *.json)
        $f.Count | Should -Be 1
        $p = Get-Content $f[0].FullName -Raw | ConvertFrom-Json
        $p.event | Should -Be 'prompt'
        $p.PSObject.Properties.Name | Should -Not -Contain 'usage'
        $p.PSObject.Properties.Name | Should -Not -Contain 'limits'
        $p.session.id | Should -Be 's1'
    }
    It 'never puts prompt text or transcript path in the payload' {
        $h = New-TestHome
        Invoke-Script 'hook.ps1' -Arguments '-Event','prompt' -Stdin '{"session_id":"s1","prompt":"SECRET-TEXT","transcript_path":"C:\\t\\TRANSCRIPT-PATH.jsonl"}' | Out-Null
        $f = @(Get-ChildItem (Join-Path $h 'outbox') -Filter *.json)
        $f.Count | Should -Be 1
        $raw = Get-Content $f[0].FullName -Raw
        ($raw | ConvertFrom-Json).event | Should -Be 'prompt'
        $raw | Should -Not -Match 'SECRET-TEXT'
        $raw | Should -Not -Match 'TRANSCRIPT-PATH'
    }
    It 'passes the session_end reason' {
        $h = New-TestHome
        Invoke-Script 'hook.ps1' -Arguments '-Event','session_end' -Stdin '{"session_id":"s1","reason":"logout"}' | Out-Null
        (Get-Content (Get-ChildItem (Join-Path $h 'outbox'))[0].FullName -Raw | ConvertFrom-Json).reason | Should -Be 'logout'
    }
    It 'takes the stop_failure type from reason, error_type or error.type' {
        foreach ($in in '{"reason":"rate_limit"}', '{"error_type":"rate_limit"}', '{"error":{"type":"rate_limit"}}') {
            $h = New-TestHome
            Invoke-Script 'hook.ps1' -Arguments '-Event','stop_failure' -Stdin $in | Out-Null
            (Get-Content (Get-ChildItem (Join-Path $h 'outbox'))[0].FullName -Raw | ConvertFrom-Json).reason | Should -Be 'rate_limit'
        }
    }
    It 'sends the remembered account on session_end after /logout cleared it' {
        $h = New-TestHome
        Invoke-Script 'hook.ps1' -Arguments '-Event','prompt' -Stdin '{"session_id":"s-lo"}' | Out-Null
        Remove-Item (Join-Path $h 'outbox') -Recurse
        $cfgDir = (Get-Content (Join-Path $h 'config.json') -Raw | ConvertFrom-Json).config_dir
        '{"numStartups":3}' | Set-Content (Join-Path $cfgDir '.claude.json')
        Invoke-Script 'hook.ps1' -Arguments '-Event','session_end' -Stdin '{"session_id":"s-lo","reason":"logout"}' | Out-Null
        $p = Get-Content (Get-ChildItem (Join-Path $h 'outbox'))[0].FullName -Raw | ConvertFrom-Json
        $p.event | Should -Be 'session_end'
        $p.account.email | Should -Be 'alice@example.com'
        $p.account.uuid | Should -Be 'u-1'
    }
    It 'reads the account from CLAUDE_CONFIG_DIR before config.json config_dir' {
        $h = New-TestHome
        $other = Join-Path $h 'other'
        New-Item -ItemType Directory $other | Out-Null
        '{"oauthAccount":{"emailAddress":"bob@example.com","accountUuid":"u-2"}}' | Set-Content (Join-Path $other '.claude.json')
        Invoke-Script 'hook.ps1' -Arguments '-Event','prompt' -Stdin '{"session_id":"s1"}' -Env @{ CLAUDE_CONFIG_DIR = $other } | Out-Null
        (Get-Content (Get-ChildItem (Join-Path $h 'outbox'))[0].FullName -Raw | ConvertFrom-Json).account.email | Should -Be 'bob@example.com'
    }
    It 'takes the project from CLAUDE_PROJECT_DIR, not a subfolder cwd' {
        $h = New-TestHome
        Invoke-Script 'hook.ps1' -Arguments '-Event','prompt' -Stdin '{"session_id":"s1","cwd":"D:\\x\\proj\\sub"}' -Env @{ CLAUDE_PROJECT_DIR = 'D:\x\proj' } | Out-Null
        $p = Get-Content (Get-ChildItem (Join-Path $h 'outbox'))[0].FullName -Raw | ConvertFrom-Json
        $p.session.project | Should -Be 'proj'
        $p.session.cwd | Should -Be 'D:\x\proj\sub'
    }
    It 'exits 0 silently on garbage input' {
        New-TestHome | Out-Null
        $r = Invoke-Script 'hook.ps1' -Arguments '-Event','stop' -Stdin 'garbage'
        $r.Code | Should -Be 0
        $r.Out | Should -BeNullOrEmpty
    }
    It 'finishes in under 1500 ms' {
        New-TestHome | Out-Null
        (Invoke-Script 'hook.ps1' -Arguments '-Event','stop' -Stdin '{"session_id":"s1"}').Ms | Should -BeLessThan 1500
    }
}

Describe 'send.ps1' {
    It 'logs, deletes its file and returns quickly when the server is unreachable' {
        $h = New-TestHome
        $ob = Join-Path $h 'outbox'
        New-Item -ItemType Directory $ob | Out-Null
        $f = Join-Path $ob 'a.json'
        '{"v":"1.0.0","event":"prompt"}' | Set-Content $f
        $old = Join-Path $ob 'old.json'
        'x' | Set-Content $old
        (Get-Item $old).LastWriteTime = (Get-Date).AddHours(-2)
        $keep = Join-Path $ob 'recent.json'
        'x' | Set-Content $keep
        $r = Invoke-Script 'send.ps1' -Arguments ('"' + $f + '"')
        $r.Code | Should -Be 0
        $r.Ms | Should -BeLessThan 7000
        Test-Path $f | Should -BeFalse
        Test-Path $old | Should -BeFalse
        Test-Path $keep | Should -BeTrue
        (Get-Content (Join-Path $h 'reporter.log') -Raw) | Should -Match 'send'
    }
    It 'prunes session state files older than 7 days' {
        $h = New-TestHome
        $ob = Join-Path $h 'outbox'
        New-Item -ItemType Directory $ob | Out-Null
        $f = Join-Path $ob 'a.json'
        '{"v":"1.0.0","event":"prompt"}' | Set-Content $f
        $st = Join-Path $h 'state'
        New-Item -ItemType Directory $st | Out-Null
        $old = Join-Path $st 'old-session.json'; '{}' | Set-Content $old
        (Get-Item $old).LastWriteTime = (Get-Date).AddDays(-8)
        $recent = Join-Path $st 'recent-session.json'; '{}' | Set-Content $recent
        (Get-Item $recent).LastWriteTime = (Get-Date).AddDays(-6)
        (Invoke-Script 'send.ps1' -Arguments ('"' + $f + '"')).Code | Should -Be 0
        Test-Path $old | Should -BeFalse
        Test-Path $recent | Should -BeTrue
    }
}
