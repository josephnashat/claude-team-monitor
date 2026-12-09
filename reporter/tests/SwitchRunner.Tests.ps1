BeforeAll {
    $script:reporter = Split-Path -Parent $PSScriptRoot
    Import-Module (Join-Path $script:reporter 'Switch.psm1') -Force
    $script:origProfile = $env:USERPROFILE
    $script:sid = '0b6a1f9e-3c2d-4e5f-8a7b-1c2d3e4f5a6b'
    $script:target = 'aiagent7@example.com'
    $script:notice = [string][char]0x26A0 + ' Joe is moving this session to aiagent7: sign in when the new window opens'
    $script:now = [datetime]::SpecifyKind([datetime]'2026-12-09T10:00:00', 'Utc')

    function script:Write-Utf8 { param([string]$Path, [string]$Text) New-Item -ItemType Directory -Path (Split-Path -Parent $Path) -Force | Out-Null; [IO.File]::WriteAllText($Path, $Text, (New-Object Text.UTF8Encoding $false)) }

    # Fake `claude auth status --text`: folder (full path, lower case) -> email it is signed in to.
    function script:New-FakeRun {
        param([hashtable]$Signed)
        return {
            param($ConfigDir)
            $e = $Signed[([IO.Path]::GetFullPath($ConfigDir).TrimEnd('\').ToLowerInvariant())]
            if ($e) { return @{ ExitCode = 0; Output = "Email: $e`nSign-in ends: between 2027-01-05 and 2027-01-08 (2027-01-08T05:35:03.149Z)" } }
            return @{ ExitCode = 1; Output = 'Not logged in. Run claude auth login to authenticate.' }
        }.GetNewClosure()
    }
    function script:Key { param([string]$Dir) [IO.Path]::GetFullPath($Dir).TrimEnd('\').ToLowerInvariant() }

    # Records every injected side effect, in order, in $script:events.
    function script:New-Fakes {
        param([string]$ExpectFolder)
        $script:events = New-Object Collections.Generic.List[object]
        $script:calls = New-Object Collections.Generic.List[object]
        $script:launches = New-Object Collections.Generic.List[object]
        $script:stopSaw = $null
        $script:launchSaw = $null
        return @{
            Call   = { param($Rpc, $Body) $script:calls.Add(@{ rpc = $Rpc; body = $Body }); $script:events.Add("call:$Rpc"); 'ok' }
            Launch = { param($Cwd, $Script) $script:launches.Add(@{ cwd = $Cwd; script = $Script }); $script:events.Add('launch'); $script:launchSaw = Get-ChildItem -LiteralPath $script:up -Recurse -File -Force | ForEach-Object { $_.FullName } }
            Notify = { param($Title, $Body) $script:events.Add("notify:$Title|$Body") }
            Sleep  = { param($Seconds) $script:events.Add("sleep:$Seconds") }
            Stop   = { param($SessionId) $script:events.Add("stop:$SessionId"); $script:stopSaw = Get-ChildItem -LiteralPath $script:up -Recurse -File -Force | ForEach-Object { $_.FullName }; 'stopped' }
        }
    }

    function script:New-Request {
        param([string]$Mode = 'auto', [string]$SessionId = $script:sid, [string]$Label = 'aiagent7', [string]$Email = $script:target, $Id = 42)
        return [pscustomobject]@{ id = $Id; session_id = $SessionId; mode = $Mode; email = $Email; label = $Label; title = 'Fix the login bug' }
    }

    function script:Invoke-TestSwitch {
        param($Request, [hashtable]$Signed = @{})
        $f = New-Fakes
        Invoke-Switch -Request $Request -Call $f.Call -Launch $f.Launch -Notify $f.Notify -Sleep $f.Sleep -Stop $f.Stop -Run (New-FakeRun $Signed) -Now $script:now
    }

    function script:Get-Result { ($script:calls | Where-Object { $_.rpc -eq 'switch_result' }) }

    # Runs statusline.ps1 in a child powershell as Claude Code would.
    function script:Invoke-Statusline {
        param([string]$Stdin, [hashtable]$Env = @{})
        $psi = New-Object Diagnostics.ProcessStartInfo
        $psi.FileName = 'powershell.exe'
        $psi.Arguments = ('-NoProfile -ExecutionPolicy Bypass -File "{0}"' -f (Join-Path $script:reporter 'statusline.ps1'))
        $psi.UseShellExecute = $false
        $psi.RedirectStandardInput = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
        $psi.EnvironmentVariables['CLAUDE_MONITOR_NO_SPAWN'] = '1'
        foreach ($k in 'CLAUDE_CONFIG_DIR', 'CLAUDE_PROJECT_DIR') { $psi.EnvironmentVariables.Remove($k) }
        foreach ($k in $Env.Keys) { $psi.EnvironmentVariables[$k] = $Env[$k] }
        $p = [Diagnostics.Process]::Start($psi)
        $bytes = [Text.Encoding]::UTF8.GetBytes($Stdin)
        $p.StandardInput.BaseStream.Write($bytes, 0, $bytes.Length)
        $p.StandardInput.Close()
        $out = $p.StandardOutput.ReadToEnd()
        $null = $p.StandardError.ReadToEnd()
        $p.WaitForExit()
        return $out
    }
}

AfterAll {
    $env:USERPROFILE = $script:origProfile
    Remove-Item Env:\CLAUDE_MONITOR_HOME -ErrorAction SilentlyContinue
}

Describe 'switch runner' {
BeforeEach {
    $script:up = Join-Path $TestDrive ('user-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $script:up -Force | Out-Null
    $env:USERPROFILE = $script:up
    $env:CLAUDE_MONITOR_HOME = Join-Path $script:up 'monitor'
    New-Item -ItemType Directory -Path $env:CLAUDE_MONITOR_HOME -Force | Out-Null
    Write-Utf8 (Join-Path $env:CLAUDE_MONITOR_HOME 'config.json') '{"supabase_url":"http://127.0.0.1:9","anon_key":"anon","device_token":"tok","config_dir":null}'
    $script:normal = Join-Path $script:up '.claude'
    $script:cwd = Join-Path $script:up 'proj'
    New-Item -ItemType Directory -Path $script:cwd -Force | Out-Null
    $script:transcript = Join-Path $script:normal "projects\D--proj\$($script:sid).jsonl"
    Write-Utf8 $script:transcript ('{"type":"user","cwd":' + ($script:cwd | ConvertTo-Json) + '}')
    Write-Utf8 (Join-Path $script:normal 'settings.json') '{"theme":"dark"}'
    $script:acctDir = Join-Path $script:up '.claude-accounts\aiagent7'
}

Describe 'Invoke-Switch' {
    It 'auto to a signed-in account: sync, stop, copy, launch, then started; no toast or sleep' {
        New-Item -ItemType Directory -Path $script:acctDir -Force | Out-Null
        Invoke-TestSwitch (New-Request) @{ (Key $script:acctDir) = $script:target }
        $script:events.ToArray() | Should -Be @("stop:$($script:sid)", 'launch', 'call:switch_result')
        # Sync before the stop; the transcript is copied after it (the old process may still write).
        $script:stopSaw | Should -Contain (Join-Path $script:acctDir 'settings.json')
        $script:stopSaw | Should -Not -Contain (Join-Path $script:acctDir "projects\D--proj\$($script:sid).jsonl")
        $script:launchSaw | Should -Contain (Join-Path $script:acctDir "projects\D--proj\$($script:sid).jsonl")
        $r = @(Get-Result)
        $r.Count | Should -Be 1
        $r[0].body.p_id | Should -Be 42
        $r[0].body.p_status | Should -Be 'started'
        $r[0].body.p_reason | Should -BeNullOrEmpty
        $script:launches[0].cwd | Should -Be $script:cwd
    }
    It 'auto to an account this PC is not signed in to: notice, toast, 30 s wait, needs_sign_in' {
        Invoke-TestSwitch (New-Request) @{}
        $script:events[0] | Should -Be 'notify:Claude monitor|Joe is moving "Fix the login bug" to aiagent7. Sign in when the new window opens.'
        $script:events[1] | Should -Be 'sleep:30'
        $script:events.ToArray()[2..4] | Should -Be @("stop:$($script:sid)", 'launch', 'call:switch_result')
        (Get-Result).body.p_status | Should -Be 'needs_sign_in'
        $st = Get-Content -LiteralPath (Join-Path $env:CLAUDE_MONITOR_HOME "state\$($script:sid).json") -Raw -Encoding UTF8 | ConvertFrom-Json
        $st.switch_notice | Should -BeExactly $script:notice
        [datetime]::Parse($st.switch_notice_until, $null, 'RoundtripKind').ToUniversalTime() | Should -Be $script:now.AddMinutes(10)
        $script:launches[0].script | Should -Match ([regex]::Escape("`$env:CLAUDE_CONFIG_DIR='" + $script:acctDir + "'"))
    }
    It 'keeps other keys in the session state file when writing the notice' {
        Write-Utf8 (Join-Path $env:CLAUDE_MONITOR_HOME "state\$($script:sid).json") '{"account_email":"a@b.com","process_pid":7}'
        Invoke-TestSwitch (New-Request) @{}
        $st = Get-Content -LiteralPath (Join-Path $env:CLAUDE_MONITOR_HOME "state\$($script:sid).json") -Raw -Encoding UTF8 | ConvertFrom-Json
        $st.account_email | Should -Be 'a@b.com'
        $st.process_pid | Should -Be 7
        $st.switch_notice | Should -BeExactly $script:notice
    }
    It 'developer mode to a signed-in account: toast and wait, then started' {
        New-Item -ItemType Directory -Path $script:acctDir -Force | Out-Null
        Invoke-TestSwitch (New-Request -Mode 'developer') @{ (Key $script:acctDir) = $script:target }
        $script:events[0] | Should -Be 'notify:Claude monitor|Joe is moving "Fix the login bug" to aiagent7. It will reopen in a new window.'
        $script:events[1] | Should -Be 'sleep:30'
        (Get-Result).body.p_status | Should -Be 'started'
        $st = Get-Content -LiteralPath (Join-Path $env:CLAUDE_MONITOR_HOME "state\$($script:sid).json") -Raw -Encoding UTF8 | ConvertFrom-Json
        $st.switch_notice | Should -BeExactly ([string][char]0x26A0 + ' Joe is moving this session to aiagent7: it will reopen in a new window')
    }
    It 'developer mode to an account this PC is not signed in to keeps the sign-in texts' {
        Invoke-TestSwitch (New-Request -Mode 'developer') @{}
        $script:events[0] | Should -Be 'notify:Claude monitor|Joe is moving "Fix the login bug" to aiagent7. Sign in when the new window opens.'
        $st = Get-Content -LiteralPath (Join-Path $env:CLAUDE_MONITOR_HOME "state\$($script:sid).json") -Raw -Encoding UTF8 | ConvertFrom-Json
        $st.switch_notice | Should -BeExactly $script:notice
        (Get-Result).body.p_status | Should -Be 'needs_sign_in'
    }
    It 'fails with no_transcript and stops nothing when the transcript is missing' {
        Remove-Item -LiteralPath $script:transcript -Force
        Invoke-TestSwitch (New-Request) @{}
        $script:events.ToArray() | Should -Be @('call:switch_result')
        (Get-Result).body.p_status | Should -Be 'failed'
        (Get-Result).body.p_reason | Should -Be 'no_transcript'
    }
    It 'fails with no_cwd when the transcript cwd no longer exists' {
        Remove-Item -LiteralPath $script:cwd -Recurse -Force
        Invoke-TestSwitch (New-Request) @{}
        $script:events.ToArray() | Should -Be @('call:switch_result')
        (Get-Result).body.p_reason | Should -Be 'no_cwd'
    }
    It 'rejects a session id with command characters: bad_request, nothing launched' {
        Invoke-TestSwitch (New-Request -SessionId 'x; rm') @{}
        $script:events.ToArray() | Should -Be @('call:switch_result')
        (Get-Result).body.p_status | Should -Be 'failed'
        (Get-Result).body.p_reason | Should -Be 'bad_request'
    }
    It 'rejects an unknown mode: bad_request, nothing launched' {
        Invoke-TestSwitch (New-Request -Mode 'shell') @{}
        (Get-Result).body.p_reason | Should -Be 'bad_request'
        $script:events.ToArray() | Should -Be @('call:switch_result')
    }
    It 'rejects an empty email: bad_request, nothing launched' {
        Invoke-TestSwitch (New-Request -Email '') @{}
        (Get-Result).body.p_reason | Should -Be 'bad_request'
        $script:events.ToArray() | Should -Be @('call:switch_result')
    }
    It 'rejects a session id with a trailing newline' {
        Invoke-TestSwitch (New-Request -SessionId ($script:sid + "`n")) @{}
        (Get-Result).body.p_reason | Should -Be 'bad_request'
        $script:events.ToArray() | Should -Be @('call:switch_result')
        Find-Transcript -SessionId ($script:sid + "`n") | Should -BeNullOrEmpty
    }
    It 'fails with launch_error and neither copies nor launches when the old process will not stop' {
        New-Item -ItemType Directory -Path $script:acctDir -Force | Out-Null
        $f = New-Fakes
        Invoke-Switch -Request (New-Request) -Call $f.Call -Launch $f.Launch -Notify $f.Notify -Sleep $f.Sleep -Stop { param($SessionId) 'still_running' } -Run (New-FakeRun @{ (Key $script:acctDir) = $script:target }) -Now $script:now
        (Get-Result).body.p_status | Should -Be 'failed'
        (Get-Result).body.p_reason | Should -Be 'launch_error'
        $script:launches.Count | Should -Be 0
        Test-Path -LiteralPath (Join-Path $script:acctDir "projects\D--proj\$($script:sid).jsonl") | Should -BeFalse
    }
    It 'names the session "this session" in the toast when it has no title' {
        $r = New-Request
        $r.title = $null
        Invoke-TestSwitch $r @{}
        $script:events[0] | Should -Be 'notify:Claude monitor|Joe is moving "this session" to aiagent7. Sign in when the new window opens.'
    }
    It 'survives a failing log write' {
        Mock Write-ReporterLog -ModuleName Switch { throw 'disk full' }
        { Invoke-TestSwitch (New-Request) @{} } | Should -Not -Throw
        { Invoke-TestSwitch (New-Request -SessionId 'x') @{} } | Should -Not -Throw
        $f = New-Fakes
        { Invoke-Switch -Request (New-Request) -Call $f.Call -Launch { param($Cwd, $Script) throw 'x' } -Notify $f.Notify -Sleep $f.Sleep -Stop $f.Stop -Run (New-FakeRun @{}) -Now $script:now } | Should -Not -Throw
    }
    It 'keeps a label like ..\..\x inside the accounts folder' {
        Invoke-TestSwitch (New-Request -Label '..\..\x') @{}
        $root = Join-Path $script:up '.claude-accounts'
        @(Get-ChildItem -LiteralPath $root -Directory).Name | Should -Be @('_.._x')
        $script:launches[0].script | Should -Match ([regex]::Escape("'" + (Join-Path $root '_.._x') + "'"))
        @(Get-ChildItem -LiteralPath $script:up -Directory).Name | Sort-Object | Should -Be @('.claude', '.claude-accounts', 'monitor', 'proj')
    }
    It 'launch script holds the fixed continue text and doubles single quotes in the cwd' {
        $odd = Join-Path $script:up "it's here"
        New-Item -ItemType Directory -Path $odd -Force | Out-Null
        Write-Utf8 $script:transcript ('{"type":"user","cwd":' + ($odd | ConvertTo-Json) + '}')
        Invoke-TestSwitch (New-Request) @{}
        $s = $script:launches[0].script
        $s | Should -Match ([regex]::Escape("claude --resume $($script:sid) 'Continue where you left off.'"))
        $s | Should -Match ([regex]::Escape("Set-Location -LiteralPath '" + ($odd -replace "'", "''") + "'"))
        $script:launches[0].cwd | Should -Be $odd
    }
    It 'clears CLAUDE_CONFIG_DIR instead of setting it when the target is the default folder' {
        Invoke-TestSwitch (New-Request) @{ (Key $script:normal) = $script:target }
        $s = $script:launches[0].script
        $s | Should -Not -Match 'CLAUDE_CONFIG_DIR='
        $s | Should -Match ([regex]::Escape('Remove-Item Env:\CLAUDE_CONFIG_DIR'))
        (Get-Result).body.p_status | Should -Be 'started'
    }
    It 'reports launch_error when the window cannot be opened' {
        $f = New-Fakes
        Invoke-Switch -Request (New-Request) -Call $f.Call -Launch { param($Cwd, $Script) throw 'no powershell' } -Notify $f.Notify -Sleep $f.Sleep -Stop $f.Stop -Run (New-FakeRun @{}) -Now $script:now
        (Get-Result).body.p_status | Should -Be 'failed'
        (Get-Result).body.p_reason | Should -Be 'launch_error'
    }
    It 'treats not_found from switch_result as done and never retries' {
        $script:n = 0
        $f = New-Fakes
        Invoke-Switch -Request (New-Request) -Call { param($Rpc, $Body) $script:n++; 'not_found' } -Launch $f.Launch -Notify $f.Notify -Sleep $f.Sleep -Stop $f.Stop -Run (New-FakeRun @{}) -Now $script:now
        $script:n | Should -Be 1
    }
    It 'switching back to the normal folder never changes it: transcript copied only' {
        # The session runs in account folder aiagent3; the target account is signed in to the normal folder.
        $a3 = Join-Path $script:up '.claude-accounts\aiagent3'
        Remove-Item -LiteralPath (Join-Path $script:normal 'projects') -Recurse -Force
        $t3 = Join-Path $a3 "projects\D--proj\$($script:sid).jsonl"
        Write-Utf8 $t3 ('{"type":"user","cwd":' + ($script:cwd | ConvertTo-Json) + '}')
        Write-Utf8 (Join-Path $a3 'settings.json') '{"theme":"light"}'
        Write-Utf8 (Join-Path $a3 'CLAUDE.md') '# account copy'
        $trustKey = $script:cwd.Replace('\', '/')
        Write-Utf8 (Join-Path $a3 '.claude.json') ('{"projects":{' + ($trustKey | ConvertTo-Json) + ':{"hasTrustDialogAccepted":true}}}')
        Write-Utf8 (Join-Path $script:normal 'CLAUDE.md') '# mine'
        Write-Utf8 (Join-Path $script:up '.claude.json') '{"oauthAccount":{"emailAddress":"aiagent7@example.com"},"projects":{}}'
        $watch = @((Join-Path $script:normal 'settings.json'), (Join-Path $script:normal 'CLAUDE.md'), (Join-Path $script:up '.claude.json'), (Join-Path $env:CLAUDE_MONITOR_HOME 'config.json'))
        $before = @($watch | ForEach-Object { [IO.File]::ReadAllText($_) })
        Invoke-TestSwitch (New-Request) @{ (Key $script:normal) = $script:target }
        (Get-Result).body.p_status | Should -Be 'started'
        @($watch | ForEach-Object { [IO.File]::ReadAllText($_) }) | Should -Be $before
        Test-Path -LiteralPath (Join-Path $script:normal 'commands') | Should -BeFalse
        Get-Content -Raw -LiteralPath (Join-Path $script:normal "projects\D--proj\$($script:sid).jsonl") | Should -Be (Get-Content -Raw -LiteralPath $t3)
    }
    It 'syncs an account folder from the normal folder even when the transcript lives in another account folder' {
        $a3 = Join-Path $script:up '.claude-accounts\aiagent3'
        Remove-Item -LiteralPath (Join-Path $script:normal 'projects') -Recurse -Force
        $t3 = Join-Path $a3 "projects\D--proj\$($script:sid).jsonl"
        Write-Utf8 $t3 ('{"type":"user","cwd":' + ($script:cwd | ConvertTo-Json) + '}')
        Write-Utf8 (Join-Path $a3 'settings.json') '{"theme":"light"}'
        Write-Utf8 (Join-Path $a3 'CLAUDE.md') '# account copy'
        $trustKey = $script:cwd.Replace('\', '/')
        Write-Utf8 (Join-Path $a3 '.claude.json') '{"projects":{}}'
        Write-Utf8 (Join-Path $script:normal 'CLAUDE.md') '# mine'
        Write-Utf8 (Join-Path $script:up '.claude.json') ('{"projects":{' + ($trustKey | ConvertTo-Json) + ':{"hasTrustDialogAccepted":true}}}')
        Invoke-TestSwitch (New-Request) @{}
        (Get-Result).body.p_status | Should -Be 'needs_sign_in'
        Get-Content -Raw -LiteralPath (Join-Path $script:acctDir 'settings.json') | Should -Be '{"theme":"dark"}'
        Get-Content -Raw -LiteralPath (Join-Path $script:acctDir 'CLAUDE.md') | Should -Be '# mine'
        (Get-Content -Raw -LiteralPath (Join-Path $script:acctDir '.claude.json') | ConvertFrom-Json).projects.$trustKey.hasTrustDialogAccepted | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $script:acctDir "projects\D--proj\$($script:sid).jsonl") | Should -BeTrue
    }
    It 'syncs from the normal folder the transcript came from when several are installed' {
        $other = Join-Path $script:up 'claude-work'
        Write-Utf8 (Join-Path $other 'settings.json') '{"theme":"work"}'
        Write-Utf8 (Join-Path $env:CLAUDE_MONITOR_HOME 'config.json') (@{ supabase_url = 'http://127.0.0.1:9'; anon_key = 'anon'; device_token = 'tok'; config_dir = $other; config_dirs = [ordered]@{ (Key $script:normal) = @{ config_dir = $script:normal }; (Key $other) = @{ config_dir = $other } } } | ConvertTo-Json -Depth 5)
        Remove-Item -LiteralPath (Join-Path $script:normal 'projects') -Recurse -Force
        Write-Utf8 (Join-Path $other "projects\D--proj\$($script:sid).jsonl") ('{"type":"user","cwd":' + ($script:cwd | ConvertTo-Json) + '}')
        Invoke-TestSwitch (New-Request) @{}
        Get-Content -Raw -LiteralPath (Join-Path $script:acctDir 'settings.json') | Should -Be '{"theme":"work"}'
    }
    It 'syncs from the default normal folder when several are installed and the transcript is in an account folder' {
        $other = Join-Path $script:up 'claude-work'
        Write-Utf8 (Join-Path $other 'settings.json') '{"theme":"work"}'
        Write-Utf8 (Join-Path $env:CLAUDE_MONITOR_HOME 'config.json') (@{ supabase_url = 'http://127.0.0.1:9'; anon_key = 'anon'; device_token = 'tok'; config_dir = $other; config_dirs = [ordered]@{ (Key $other) = @{ config_dir = $other }; (Key $script:normal) = @{ config_dir = $script:normal } } } | ConvertTo-Json -Depth 5)
        Remove-Item -LiteralPath (Join-Path $script:normal 'projects') -Recurse -Force
        Write-Utf8 (Join-Path $script:up ".claude-accounts\aiagent3\projects\D--proj\$($script:sid).jsonl") ('{"type":"user","cwd":' + ($script:cwd | ConvertTo-Json) + '}')
        Invoke-TestSwitch (New-Request) @{}
        Get-Content -Raw -LiteralPath (Join-Path $script:acctDir 'settings.json') | Should -Be '{"theme":"dark"}'
    }
    It 'logs results only: no title, email, label or path' {
        Invoke-TestSwitch (New-Request) @{}
        $log = Get-Content -LiteralPath (Join-Path $env:CLAUDE_MONITOR_HOME 'reporter.log') -Raw
        $log | Should -Match '42'
        $log | Should -Match 'needs_sign_in'
        foreach ($t in 'Fix the login', 'aiagent7', $script:up, 'Continue') { $log | Should -Not -Match ([regex]::Escape($t)) }
    }
}

Describe 'Start-ResumeWindow' {
    It 'opens a visible powershell in USERPROFILE with the script (which goes to the cwd) as one quoted -Command argument' {
        # Windows PowerShell 5.1 reads -WorkingDirectory as a wildcard path: a cwd with [ or ] fails there.
        Mock Start-Process -ModuleName Switch { }
        & (Get-Module Switch) { Start-ResumeWindow -Cwd 'C:\a [b]' -Script "Set-Location -LiteralPath 'C:\a [b]'; claude" }
        Should -Invoke Start-Process -ModuleName Switch -Times 1 -Exactly -ParameterFilter {
            $FilePath -eq 'powershell' -and $WorkingDirectory -eq $env:USERPROFILE -and
            (($ArgumentList -join '|') -eq ('-NoExit|-NoProfile|-ExecutionPolicy|Bypass|-Command|"Set-Location -LiteralPath ''C:\a [b]''; claude"'))
        }
    }
    It 'a cwd with brackets reaches the launch script as a literal path' {
        $odd = Join-Path $script:up 'proj [v2]'
        New-Item -ItemType Directory -Path $odd -Force | Out-Null
        Write-Utf8 $script:transcript ('{"type":"user","cwd":' + ($odd | ConvertTo-Json) + '}')
        Invoke-TestSwitch (New-Request) @{}
        (Get-Result).body.p_status | Should -Be 'needs_sign_in'
        $script:launches[0].script | Should -Match ([regex]::Escape("Set-Location -LiteralPath '" + $odd + "'"))
    }
}

Describe 'switch.ps1' {
    It 'exits 0 silently and logs only the error kind when the server cannot be reached' {
        $psi = New-Object Diagnostics.ProcessStartInfo
        $psi.FileName = 'powershell.exe'
        $psi.Arguments = ('-NoProfile -ExecutionPolicy Bypass -File "{0}"' -f (Join-Path $script:reporter 'switch.ps1'))
        $psi.UseShellExecute = $false
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.EnvironmentVariables['USERPROFILE'] = $script:up
        $psi.EnvironmentVariables['CLAUDE_MONITOR_HOME'] = $env:CLAUDE_MONITOR_HOME
        $p = [Diagnostics.Process]::Start($psi)
        $out = $p.StandardOutput.ReadToEnd() + $p.StandardError.ReadToEnd()
        $p.WaitForExit()
        $p.ExitCode | Should -Be 0
        $out.Trim() | Should -BeNullOrEmpty
        Get-Content -LiteralPath (Join-Path $env:CLAUDE_MONITOR_HOME 'reporter.log') -Raw | Should -Match 'switch poll: \w+'
    }
}

Describe 'Invoke-SwitchPoll' {
    BeforeEach {
        $script:pollCalls = New-Object Collections.Generic.List[object]
        $script:pollReply = [pscustomobject]@{ requests = @(); logins_due = $true }
        $script:pollCall = {
            param($Rpc, $Body)
            $script:pollCalls.Add(@{ rpc = $Rpc; body = $Body })
            if ($Rpc -eq 'next_switch') { return $script:pollReply }
            return 'ok'
        }
        $script:run = New-FakeRun @{ (Key $script:normal) = 'dev@example.com' }
    }
    It 'sends report_logins once when logins are due' {
        Invoke-SwitchPoll -Call $script:pollCall -Run $script:run -Now $script:now
        @($script:pollCalls | ForEach-Object { $_.rpc }) | Should -Be @('next_switch', 'report_logins')
        $l = @($script:pollCalls[1].body.p_logins)
        $l.Count | Should -Be 1
        $l[0].email | Should -Be 'dev@example.com'
        $l[0].signed_in | Should -BeTrue
        $l[0].ends_at | Should -Be '2027-01-08T05:35:03.149Z'
        @($l[0].Keys) | Should -Not -Contain 'known'
    }
    It 'sends an empty login list as a JSON array' {
        $run = New-FakeRun @{}
        Invoke-SwitchPoll -Call $script:pollCall -Run $run -Now $script:now
        $script:pollCalls[1].rpc | Should -Be 'report_logins'
        (@{ p_logins = $script:pollCalls[1].body.p_logins } | ConvertTo-Json -Compress) | Should -Be '{"p_logins":[]}'
    }
    It 'sends no login report when not due' {
        $script:pollReply = [pscustomobject]@{ requests = @(); logins_due = $false }
        Invoke-SwitchPoll -Call $script:pollCall -Run $script:run -Now $script:now
        @($script:pollCalls | ForEach-Object { $_.rpc }) | Should -Be @('next_switch')
    }
    It 'sends at most one due login report per hour' {
        Invoke-SwitchPoll -Call $script:pollCall -Run $script:run -Now $script:now
        Invoke-SwitchPoll -Call $script:pollCall -Run $script:run -Now $script:now.AddMinutes(30)
        @($script:pollCalls | Where-Object { $_.rpc -eq 'report_logins' }).Count | Should -Be 1
        Invoke-SwitchPoll -Call $script:pollCall -Run $script:run -Now $script:now.AddMinutes(61)
        @($script:pollCalls | Where-Object { $_.rpc -eq 'report_logins' }).Count | Should -Be 2
    }
    It 'runs each request in order and reports logins once more after the switches' {
        $script:pollReply = [pscustomobject]@{ requests = @((New-Request -Id 1), (New-Request -Id 2 -SessionId 'bad')); logins_due = $false }
        $f = New-Fakes
        Invoke-SwitchPoll -Call $script:pollCall -Run $script:run -Now $script:now -Launch $f.Launch -Notify $f.Notify -Sleep $f.Sleep -Stop $f.Stop
        @($script:pollCalls | ForEach-Object { $_.rpc }) | Should -Be @('next_switch', 'switch_result', 'switch_result', 'report_logins')
        $script:pollCalls[1].body.p_id | Should -Be 1
        $script:pollCalls[2].body.p_id | Should -Be 2
        $script:pollCalls[2].body.p_reason | Should -Be 'bad_request'
    }
    It 'a batch writes every notice first, then shows one toast and waits once' {
        $sid2 = $script:sid2 = '1c7b2a0f-4d3e-4f60-9b8c-2d3e4f5a6b7c'
        Write-Utf8 (Join-Path $script:normal "projects\D--proj\$sid2.jsonl") ('{"type":"user","cwd":' + ($script:cwd | ConvertTo-Json) + '}')
        $script:pollReply = [pscustomobject]@{ requests = @((New-Request -Id 1), (New-Request -Id 2 -SessionId $sid2), (New-Request -Id 3 -SessionId 'bad')); logins_due = $false }
        $f = New-Fakes
        $f.Notify = {
            param($Title, $Body)
            $script:events.Add("notify:$Title|$Body")
            # Both notices are written before the toast.
            foreach ($s in $script:sid, $script:sid2) { Test-Path -LiteralPath (Join-Path $env:CLAUDE_MONITOR_HOME "state\$s.json") | Should -BeTrue }
        }
        Invoke-SwitchPoll -Call $script:pollCall -Run (New-FakeRun @{}) -Now $script:now -Launch $f.Launch -Notify $f.Notify -Sleep $f.Sleep -Stop $f.Stop
        $ev = $script:events.ToArray()
        @($ev | Where-Object { $_ -like 'notify:*' }).Count | Should -Be 1
        @($ev | Where-Object { $_ -like 'sleep:*' }) | Should -Be @('sleep:30')
        $ev[0] | Should -Be 'notify:Claude monitor|Joe is moving "Fix the login bug" to aiagent7. Sign in when the new window opens.'
        $ev[1] | Should -Be 'sleep:30'
        @($ev | Where-Object { $_ -like 'stop:*' }) | Should -Be @("stop:$($script:sid)", "stop:$sid2")
        foreach ($s in $script:sid, $sid2) {
            (Get-Content -LiteralPath (Join-Path $env:CLAUDE_MONITOR_HOME "state\$s.json") -Raw -Encoding UTF8 | ConvertFrom-Json).switch_notice | Should -BeExactly $script:notice
        }
        $res = @($script:pollCalls | Where-Object { $_.rpc -eq 'switch_result' })
        @($res | ForEach-Object { $_.body.p_id }) | Should -Be @(1, 2, 3)
        @($res | ForEach-Object { $_.body.p_status }) | Should -Be @('needs_sign_in', 'needs_sign_in', 'failed')
    }
    It 'a batch of signed-in auto switches shows no toast and does not wait' {
        $sid2 = '1c7b2a0f-4d3e-4f60-9b8c-2d3e4f5a6b7c'
        Write-Utf8 (Join-Path $script:normal "projects\D--proj\$sid2.jsonl") ('{"type":"user","cwd":' + ($script:cwd | ConvertTo-Json) + '}')
        New-Item -ItemType Directory -Path $script:acctDir -Force | Out-Null
        $script:pollReply = [pscustomobject]@{ requests = @((New-Request -Id 1), (New-Request -Id 2 -SessionId $sid2)); logins_due = $false }
        $f = New-Fakes
        Invoke-SwitchPoll -Call $script:pollCall -Run (New-FakeRun @{ (Key $script:acctDir) = $script:target }) -Now $script:now -Launch $f.Launch -Notify $f.Notify -Sleep $f.Sleep -Stop $f.Stop
        @($script:events.ToArray() | Where-Object { $_ -like 'notify:*' -or $_ -like 'sleep:*' }).Count | Should -Be 0
        @($script:events.ToArray() | Where-Object { $_ -eq 'launch' }).Count | Should -Be 2
    }
    It 'stops quietly on a server error' {
        $script:pollReply = [pscustomobject]@{ error = 'bad_token' }
        Invoke-SwitchPoll -Call $script:pollCall -Run $script:run -Now $script:now
        @($script:pollCalls | ForEach-Object { $_.rpc }) | Should -Be @('next_switch')
    }
    It 'never throws when the call fails' {
        { Invoke-SwitchPoll -Call { param($Rpc, $Body) throw 'offline' } -Run $script:run -Now $script:now } | Should -Not -Throw
    }
}

Describe 'prompt requests' {
    BeforeAll {
        $script:promptNotice = [string][char]0x26A0 + ' Joe sent a prompt to this session: it will reopen in a new window'
        $script:promptToast = 'notify:Claude monitor|Joe sent a prompt to "Fix the login bug". It will reopen in a new window.'
        function script:New-PromptRequest {
            param($Id = 50, $Prompt = 'continue with the tests', [string]$SessionId = $script:sid)
            return [pscustomobject]@{ id = $Id; kind = 'prompt'; session_id = $SessionId; mode = $null; email = 'dev@example.com'; label = 'dev'; title = 'Fix the login bug'; prompt = $Prompt }
        }
        function script:Invoke-TestPoll {
            param([object[]]$Requests, [hashtable]$Signed = @{}, [scriptblock]$Stop)
            $script:pollCalls = New-Object Collections.Generic.List[object]
            $script:pollReply = [pscustomobject]@{ requests = $Requests; logins_due = $false }
            $f = New-Fakes
            if ($Stop) { $f.Stop = $Stop }
            $call = {
                param($Rpc, $Body)
                $script:pollCalls.Add(@{ rpc = $Rpc; body = $Body })
                if ($Rpc -eq 'next_switch') { return $script:pollReply }
                if ($Rpc -eq 'switch_result') { $script:calls.Add(@{ rpc = $Rpc; body = $Body }); $script:events.Add("call:$Rpc") }
                return 'ok'
            }
            Invoke-SwitchPoll -Call $call -Run (New-FakeRun $Signed) -Now $script:now -Launch $f.Launch -Notify $f.Notify -Sleep $f.Sleep -Stop $f.Stop
        }
        function script:Get-State { Get-Content -LiteralPath (Join-Path $env:CLAUDE_MONITOR_HOME "state\$($script:sid).json") -Raw -Encoding UTF8 | ConvertFrom-Json }
    }
    BeforeEach {
        Mock Find-ClaudeExe -ModuleName Switch { 'C:\Tools\claude.exe' }
        $script:promptFile = Join-Path $env:CLAUDE_MONITOR_HOME 'prompts\50.txt'
    }
    It 'prompt to a signed-in session: notice, toast, wait, stop, prompt file, state, launch, started' {
        $before = @(Get-ChildItem -LiteralPath $script:normal -Recurse -Force | ForEach-Object { $_.FullName })
        Invoke-TestPoll @(New-PromptRequest -Prompt "  He said `"hi`"`n  ") @{ (Key $script:normal) = 'dev@example.com' }
        $ev = $script:events.ToArray()
        $ev | Should -Be @($script:promptToast, 'sleep:30', "stop:$($script:sid)", 'launch', 'call:switch_result')
        $r = @(Get-Result)
        $r[0].body.p_id | Should -Be 50
        $r[0].body.p_status | Should -Be 'started'
        $r[0].body.p_reason | Should -BeNullOrEmpty
        # The prompt file is written after the stop and before the launch, holding the trimmed prompt.
        $script:stopSaw | Should -Not -Contain $script:promptFile
        $script:launchSaw | Should -Contain $script:promptFile
        [IO.File]::ReadAllText($script:promptFile, [Text.Encoding]::UTF8) | Should -BeExactly 'He said "hi"'
        # Same folder: no account folder, no copy, nothing added to the developer's folder.
        Test-Path -LiteralPath (Join-Path $script:up '.claude-accounts') | Should -BeFalse
        @(Get-ChildItem -LiteralPath $script:normal -Recurse -Force | ForEach-Object { $_.FullName }) | Should -Be $before
        $st = Get-State
        $st.prompt_request_id | Should -Be 50
        [datetime]::Parse($st.prompt_opened_at, $null, 'RoundtripKind').ToUniversalTime() | Should -BeGreaterThan (Get-Date).ToUniversalTime().AddMinutes(-1)
        $script:launches[0].cwd | Should -Be $script:cwd
        $s = $script:launches[0].script
        $s | Should -Match ([regex]::Escape('Remove-Item Env:\CLAUDE_CONFIG_DIR'))
        $s | Should -Match ([regex]::Escape("& 'C:\Tools\claude.exe' --resume $($script:sid) --% -- %CLAUDE_MONITOR_PROMPT%"))
        $s | Should -Match ([regex]::Escape("'" + $script:promptFile + "'"))
        $s | Should -Not -Match '"'
    }
    It 'writes the prompt notice before the toast and clears it when the new window opens' {
        $script:noticeAtToast = $null
        $f = New-Fakes
        $script:pollCalls = New-Object Collections.Generic.List[object]
        $script:pollReply = [pscustomobject]@{ requests = @(New-PromptRequest); logins_due = $false }
        $notify = { param($Title, $Body) $script:events.Add("notify:$Title|$Body"); $script:noticeAtToast = (Get-State).switch_notice }
        $call = { param($Rpc, $Body) if ($Rpc -eq 'next_switch') { return $script:pollReply }; $script:calls.Add(@{ rpc = $Rpc; body = $Body }); 'ok' }
        Invoke-SwitchPoll -Call $call -Run (New-FakeRun @{ (Key $script:normal) = 'dev@example.com' }) -Now $script:now -Launch $f.Launch -Notify $notify -Sleep $f.Sleep -Stop $f.Stop
        $script:noticeAtToast | Should -BeExactly $script:promptNotice
        (Get-Result).body.p_status | Should -Be 'started'
        & (Get-Module Switch) { param($s, $d, $n) Get-SessionNotice -SessionId $s -ConfigDir $d -Now $n } $script:sid $script:normal $script:now | Should -BeNullOrEmpty
    }
    It 'runs in the account folder holding the transcript, without syncing it' {
        $a3 = Join-Path $script:up '.claude-accounts\aiagent3'
        Remove-Item -LiteralPath (Join-Path $script:normal 'projects') -Recurse -Force
        Write-Utf8 (Join-Path $a3 "projects\D--proj\$($script:sid).jsonl") ('{"type":"user","cwd":' + ($script:cwd | ConvertTo-Json) + '}')
        Invoke-TestPoll @(New-PromptRequest) @{ (Key $a3) = 'dev@example.com' }
        (Get-Result).body.p_status | Should -Be 'started'
        $script:launches[0].script | Should -Match ([regex]::Escape("`$env:CLAUDE_CONFIG_DIR='" + $a3 + "'"))
        Test-Path -LiteralPath (Join-Path $a3 'settings.json') | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $env:CLAUDE_MONITOR_HOME 'config.json') | Should -BeTrue
        (Get-Content -Raw -LiteralPath (Join-Path $env:CLAUDE_MONITOR_HOME 'config.json')) | Should -Not -Match 'aiagent3'
    }
    It 'fails with not_signed_in before any notice, stop or launch when the folder is signed out' {
        Invoke-TestPoll @(New-PromptRequest) @{}
        $script:events.ToArray() | Should -Be @('call:switch_result')
        (Get-Result).body.p_status | Should -Be 'failed'
        (Get-Result).body.p_reason | Should -Be 'not_signed_in'
        Test-Path -LiteralPath (Join-Path $env:CLAUDE_MONITOR_HOME "state\$($script:sid).json") | Should -BeFalse
        Test-Path -LiteralPath $script:promptFile | Should -BeFalse
    }
    It 'fails with not_signed_in before any notice, stop or launch when the folder is signed in to another account' {
        Invoke-TestPoll @(New-PromptRequest) @{ (Key $script:normal) = 'someone.else@example.com' }
        $script:events.ToArray() | Should -Be @('call:switch_result')
        (Get-Result).body.p_status | Should -Be 'failed'
        (Get-Result).body.p_reason | Should -Be 'not_signed_in'
        Test-Path -LiteralPath (Join-Path $env:CLAUDE_MONITOR_HOME "state\$($script:sid).json") | Should -BeFalse
        Test-Path -LiteralPath $script:promptFile | Should -BeFalse
    }
    It 'compares the signed-in email with the request email ignoring case' {
        Invoke-TestPoll @(New-PromptRequest) @{ (Key $script:normal) = 'Dev@Example.COM' }
        (Get-Result).body.p_status | Should -Be 'started'
    }
    It 'each poll deletes prompt files older than 60 minutes and keeps newer ones' {
        $dir = Join-Path $env:CLAUDE_MONITOR_HOME 'prompts'
        $old = Join-Path $dir '7.txt'
        $fresh = Join-Path $dir '8.txt'
        $other = Join-Path $dir 'keep.log'
        foreach ($f in $old, $fresh, $other) { Write-Utf8 $f 'x' }
        $nowUtc = (Get-Date).ToUniversalTime()
        (Get-Item -LiteralPath $old).LastWriteTimeUtc = $nowUtc.AddMinutes(-61)
        (Get-Item -LiteralPath $other).LastWriteTimeUtc = $nowUtc.AddMinutes(-61)
        (Get-Item -LiteralPath $fresh).LastWriteTimeUtc = $nowUtc.AddMinutes(-59)
        $script:pollReply = [pscustomobject]@{ requests = @(); logins_due = $false }
        Invoke-SwitchPoll -Call { param($Rpc, $Body) if ($Rpc -eq 'next_switch') { return $script:pollReply }; 'ok' } -Run (New-FakeRun @{}) -Now $nowUtc
        Test-Path -LiteralPath $old | Should -BeFalse
        Test-Path -LiteralPath $fresh | Should -BeTrue
        Test-Path -LiteralPath $other | Should -BeTrue
    }
    It 'cleans up old prompt files even when the server cannot be reached' {
        $old = Join-Path $env:CLAUDE_MONITOR_HOME 'prompts\9.txt'
        Write-Utf8 $old 'x'
        $nowUtc = (Get-Date).ToUniversalTime()
        (Get-Item -LiteralPath $old).LastWriteTimeUtc = $nowUtc.AddMinutes(-120)
        Invoke-SwitchPoll -Call { param($Rpc, $Body) throw 'offline' } -Run (New-FakeRun @{}) -Now $nowUtc
        Test-Path -LiteralPath $old | Should -BeFalse
    }
    It 'rejects a prompt that is too long, empty or not text: bad_request, nothing launched' {
        $signed = @{ (Key $script:normal) = 'dev@example.com' }
        foreach ($p in ('x' * 2001), '   ', $null, 42) {
            Invoke-TestPoll @(New-PromptRequest -Prompt $p) $signed
            $script:events.ToArray() | Should -Be @('call:switch_result')
            (Get-Result).body.p_reason | Should -Be 'bad_request'
        }
    }
    It 'accepts a prompt of exactly 2000 characters, counting an emoji as one' {
        $p = ('x' * 1999) + [char]::ConvertFromUtf32(0x1F600)
        Invoke-TestPoll @(New-PromptRequest -Prompt $p) @{ (Key $script:normal) = 'dev@example.com' }
        (Get-Result).body.p_status | Should -Be 'started'
        [IO.File]::ReadAllText($script:promptFile, [Text.Encoding]::UTF8) | Should -BeExactly $p
    }
    It 'rejects a bad session id and an unknown kind: bad_request' {
        Invoke-TestPoll @(New-PromptRequest -SessionId 'x; calc') @{ (Key $script:normal) = 'dev@example.com' }
        (Get-Result).body.p_reason | Should -Be 'bad_request'
        $r = New-PromptRequest
        $r.kind = 'shell'
        Invoke-TestPoll @($r) @{ (Key $script:normal) = 'dev@example.com' }
        (Get-Result).body.p_reason | Should -Be 'bad_request'
        $script:events.ToArray() | Should -Be @('call:switch_result')
    }
    It 'fails with launch_error before any notice when no claude.exe is installed' {
        Mock Find-ClaudeExe -ModuleName Switch { $null }
        Invoke-TestPoll @(New-PromptRequest) @{ (Key $script:normal) = 'dev@example.com' }
        $script:events.ToArray() | Should -Be @('call:switch_result')
        (Get-Result).body.p_reason | Should -Be 'launch_error'
    }
    It 'fails with launch_error and writes no prompt file when the old process will not stop' {
        Invoke-TestPoll @(New-PromptRequest) @{ (Key $script:normal) = 'dev@example.com' } -Stop { param($SessionId) $script:events.Add('stop'); 'still_running' }
        (Get-Result).body.p_status | Should -Be 'failed'
        (Get-Result).body.p_reason | Should -Be 'launch_error'
        $script:launches.Count | Should -Be 0
        Test-Path -LiteralPath $script:promptFile | Should -BeFalse
    }
    It 'removes the prompt file when the window cannot be opened' {
        $script:pollCalls = New-Object Collections.Generic.List[object]
        $script:pollReply = [pscustomobject]@{ requests = @(New-PromptRequest); logins_due = $false }
        $f = New-Fakes
        $call = { param($Rpc, $Body) if ($Rpc -eq 'next_switch') { return $script:pollReply }; $script:calls.Add(@{ rpc = $Rpc; body = $Body }); 'ok' }
        Invoke-SwitchPoll -Call $call -Run (New-FakeRun @{ (Key $script:normal) = 'dev@example.com' }) -Now $script:now -Launch { param($Cwd, $Script) throw 'no powershell' } -Notify $f.Notify -Sleep $f.Sleep -Stop $f.Stop
        (Get-Result).body.p_reason | Should -Be 'launch_error'
        Test-Path -LiteralPath $script:promptFile | Should -BeFalse
    }
    It 'a mixed batch (one switch, one prompt) shows one toast and waits once' {
        $sid2 = '1c7b2a0f-4d3e-4f60-9b8c-2d3e4f5a6b7c'
        Write-Utf8 (Join-Path $script:normal "projects\D--proj\$sid2.jsonl") ('{"type":"user","cwd":' + ($script:cwd | ConvertTo-Json) + '}')
        Invoke-TestPoll @((New-Request -Id 1), (New-PromptRequest -Id 50 -SessionId $sid2)) @{ (Key $script:normal) = 'dev@example.com' }
        $ev = $script:events.ToArray()
        @($ev | Where-Object { $_ -like 'notify:*' }) | Should -Be @('notify:Claude monitor|Joe is moving "Fix the login bug" to aiagent7. Sign in when the new window opens.')
        @($ev | Where-Object { $_ -like 'sleep:*' }) | Should -Be @('sleep:30')
        @($ev | Where-Object { $_ -like 'stop:*' }) | Should -Be @("stop:$($script:sid)", "stop:$sid2")
        @(Get-Result | ForEach-Object { $_.body.p_status }) | Should -Be @('needs_sign_in', 'started')
        (Get-Content -LiteralPath (Join-Path $env:CLAUDE_MONITOR_HOME "state\$sid2.json") -Raw -Encoding UTF8 | ConvertFrom-Json).prompt_request_id | Should -Be 50
    }
    It 'treats a request without kind as a switch' {
        $r = New-Request
        Invoke-TestPoll @($r) @{}
        (Get-Result).body.p_status | Should -Be 'needs_sign_in'
    }
    It 'never logs the prompt text' {
        Invoke-TestPoll @(New-PromptRequest -Prompt 'secret plan alpha') @{ (Key $script:normal) = 'dev@example.com' }
        Invoke-TestPoll @(New-PromptRequest -Prompt 'secret plan alpha') @{}
        $log = Get-Content -LiteralPath (Join-Path $env:CLAUDE_MONITOR_HOME 'reporter.log') -Raw
        $log | Should -Match 'started'
        $log | Should -Not -Match 'secret plan'
    }
}

Describe 'prompt launch script delivers the prompt byte-identical' {
    BeforeAll {
        # A fake claude.exe (a real Windows executable, like the native installer's) that writes the
        # arguments it received, its CLAUDE_CONFIG_DIR and its working folder to FAKE_CLAUDE_OUT.
        $script:fakeDir = Join-Path $TestDrive 'fakebin'
        New-Item -ItemType Directory -Path $script:fakeDir -Force | Out-Null
        $script:fakeExe = Join-Path $script:fakeDir 'claude.exe'
        Add-Type -OutputType ConsoleApplication -OutputAssembly $script:fakeExe -TypeDefinition @'
using System; using System.IO; using System.Text;
public static class FakeClaude { public static int Main(string[] a) {
  string o = Environment.GetEnvironmentVariable("FAKE_CLAUDE_OUT");
  File.WriteAllText(o, string.Join("\u0001", a), new UTF8Encoding(false));
  File.WriteAllText(o + ".env", (Environment.GetEnvironmentVariable("CLAUDE_CONFIG_DIR") ?? "") + "\u0001" + Environment.CurrentDirectory, new UTF8Encoding(false));
  return 0; } }
'@
        $script:payloadMarker = Join-Path $TestDrive 'executed.txt'
        $script:prompts = @(
            ('He said "hi" $(calc) ' + '`' + 'n; & | ''x'''),
            "first line`r`nsecond `"quoted part`" line`n`tthird; & | `$env:PATH",
            'ends with a backslash \',
            '"; calc; "',
            '" & calc & "',
            ('$(New-Item -ItemType File -Path ''' + $script:payloadMarker + ''')'),
            ('"; New-Item -ItemType File -Path ''' + $script:payloadMarker + '''; "'),
            '%PATH% %CLAUDE_MONITOR_PROMPT% ^& !x!',
            'C:\dir with\ "x"\\',
            "caf$([char]0xE9) $([char]::ConvertFromUtf32(0x1F600)) done",
            "- bullet`n- two",
            '--help'
        )
    }
    It 'passes <_> unchanged as the --resume prompt argument, after --' -ForEach @(0..11) {
        $prompt = $script:prompts[$_]
        $folder = Join-Path $TestDrive 'acct [1]'
        $cwd = Join-Path $TestDrive "it's here"
        New-Item -ItemType Directory -Path $folder, $cwd -Force | Out-Null
        $pf = Join-Path $TestDrive "prompt-$_.txt"
        [IO.File]::WriteAllText($pf, $prompt, (New-Object Text.UTF8Encoding $false))
        $out = Join-Path $TestDrive "out-$_.txt"
        $sid = $script:sid
        $exe = $script:fakeExe
        $s = & (Get-Module Switch) { param($a, $b, $c, $d, $e) New-PromptResumeScript -SessionId $a -Folder $b -Cwd $c -PromptFile $d -Claude $e } $sid $folder $cwd $pf $exe
        # Run it as Start-ResumeWindow does (one double-quoted -Command argument), without a window.
        $psi = New-Object Diagnostics.ProcessStartInfo
        $psi.FileName = 'powershell.exe'
        $psi.Arguments = '-NoProfile -ExecutionPolicy Bypass -Command "' + $s + '"'
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.EnvironmentVariables['FAKE_CLAUDE_OUT'] = $out
        $psi.EnvironmentVariables.Remove('CLAUDE_MONITOR_PROMPT')
        $p = [Diagnostics.Process]::Start($psi)
        $err = $p.StandardError.ReadToEndAsync()
        $null = $p.StandardOutput.ReadToEnd()
        $p.WaitForExit()
        $err.Result | Should -BeNullOrEmpty
        $got = [IO.File]::ReadAllText($out, [Text.Encoding]::UTF8) -split [char]1
        # Exactly --resume <id> -- <prompt>: options end before the prompt, so "- x" or "--help" is text.
        $got.Count | Should -Be 4
        $got[0] | Should -BeExactly '--resume'
        $got[1] | Should -BeExactly $sid
        $got[2] | Should -BeExactly '--'
        $got[3] | Should -BeExactly $prompt
        $seen = [IO.File]::ReadAllText($out + '.env', [Text.Encoding]::UTF8) -split [char]1
        $seen[0] | Should -BeExactly $folder
        $seen[1] | Should -BeExactly $cwd
        Test-Path -LiteralPath $pf | Should -BeFalse
        Test-Path -LiteralPath $script:payloadMarker | Should -BeFalse
    }
    It 'runs nothing when the prompt file is missing' {
        $out = Join-Path $TestDrive 'out-missing.txt'
        $s = & (Get-Module Switch) { param($a, $b, $c, $d, $e) New-PromptResumeScript -SessionId $a -Folder $b -Cwd $c -PromptFile $d -Claude $e } $script:sid $TestDrive $TestDrive (Join-Path $TestDrive 'nope.txt') $script:fakeExe
        $psi = New-Object Diagnostics.ProcessStartInfo
        $psi.FileName = 'powershell.exe'
        $psi.Arguments = '-NoProfile -ExecutionPolicy Bypass -Command "' + $s + '"'
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.EnvironmentVariables['FAKE_CLAUDE_OUT'] = $out
        $p = [Diagnostics.Process]::Start($psi)
        $null = $p.StandardError.ReadToEndAsync()
        $null = $p.StandardOutput.ReadToEnd()
        $p.WaitForExit()
        Test-Path -LiteralPath $out | Should -BeFalse
    }
    It 'reads and deletes the prompt file before going to the session folder (a missing folder leaves no file)' {
        $out = Join-Path $TestDrive 'out-nocwd.txt'
        $pf = Join-Path $TestDrive 'prompt-nocwd.txt'
        [IO.File]::WriteAllText($pf, 'private prompt', (New-Object Text.UTF8Encoding $false))
        $s = & (Get-Module Switch) { param($a, $b, $c, $d, $e) New-PromptResumeScript -SessionId $a -Folder $b -Cwd $c -PromptFile $d -Claude $e } $script:sid $TestDrive (Join-Path $TestDrive 'gone-folder') $pf $script:fakeExe
        $psi = New-Object Diagnostics.ProcessStartInfo
        $psi.FileName = 'powershell.exe'
        $psi.Arguments = '-NoProfile -ExecutionPolicy Bypass -Command "' + $s + '"'
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.EnvironmentVariables['FAKE_CLAUDE_OUT'] = $out
        $p = [Diagnostics.Process]::Start($psi)
        $null = $p.StandardError.ReadToEndAsync()
        $null = $p.StandardOutput.ReadToEnd()
        $p.WaitForExit()
        Test-Path -LiteralPath $pf | Should -BeFalse
        Test-Path -LiteralPath $out | Should -BeFalse
    }
    It 'refuses a bad session id' {
        { & (Get-Module Switch) { New-PromptResumeScript -SessionId 'x; calc' -Folder 'C:\a' -Cwd 'C:\b' -PromptFile 'C:\c.txt' -Claude 'C:\claude.exe' } } | Should -Throw
    }
}

Describe 'statusline.ps1 switch notice' {
    BeforeEach {
        $script:fixture = Get-Content (Join-Path $PSScriptRoot 'fixtures\statusline.json') -Raw -Encoding UTF8
        $script:fsid = 'bafa1f7a-f963-417c-b8c7-953e6951be46'
        $cfgDir = Join-Path $script:up 'claudecfg'
        Write-Utf8 (Join-Path $cfgDir '.claude.json') '{"oauthAccount":{"emailAddress":"alice@example.com","accountUuid":"u-1"}}'
        Write-Utf8 (Join-Path $env:CLAUDE_MONITOR_HOME 'config.json') (@{ supabase_url = 'http://127.0.0.1:9'; anon_key = 'anon'; device_token = 'tok'; config_dir = $cfgDir } | ConvertTo-Json)
        $script:stateFile = Join-Path $env:CLAUDE_MONITOR_HOME "state\$($script:fsid).json"
    }
    It 'prints the notice while it is valid and keeps it in the state file' {
        Write-Utf8 $script:stateFile (@{ switch_notice = $script:notice; switch_notice_until = (Get-Date).ToUniversalTime().AddMinutes(5).ToString('o'); account_email = 'alice@example.com' } | ConvertTo-Json)
        $out = Invoke-Statusline $script:fixture
        $out.Trim() | Should -BeExactly $script:notice
        (Get-Content -LiteralPath $script:stateFile -Raw -Encoding UTF8 | ConvertFrom-Json).switch_notice | Should -BeExactly $script:notice
        # A second run (report not due) still shows it.
        (Invoke-Statusline $script:fixture).Trim() | Should -BeExactly $script:notice
    }
    It 'prints the normal line after the notice expired' {
        Write-Utf8 $script:stateFile (@{ switch_notice = $script:notice; switch_notice_until = (Get-Date).ToUniversalTime().AddMinutes(-1).ToString('o') } | ConvertTo-Json)
        $out = Invoke-Statusline $script:fixture
        $out | Should -Match ('week 34% ' + [char]0x00B7 + ' 5h 19%')
        $out | Should -Not -Match 'Joe is moving'
    }
    It 'does not show the notice in the new window running in the target folder' {
        $target = Join-Path $script:up '.claude-accounts\aiagent7'
        New-Item -ItemType Directory -Path $target -Force | Out-Null
        Write-Utf8 $script:stateFile (@{ switch_notice = $script:notice; switch_notice_until = (Get-Date).ToUniversalTime().AddMinutes(5).ToString('o'); switch_notice_folder = $target } | ConvertTo-Json)
        $out = Invoke-Statusline $script:fixture -Env @{ CLAUDE_CONFIG_DIR = $target }
        $out | Should -Not -Match 'Joe is moving'
    }
}
}
