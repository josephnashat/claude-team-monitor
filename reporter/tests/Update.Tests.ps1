BeforeAll {
    $script:reporter = Split-Path -Parent $PSScriptRoot
    Import-Module (Join-Path $script:reporter 'ClaudeMonitor.psm1') -Force
    Import-Module (Join-Path $script:reporter 'Update.psm1') -Force
    Import-Module (Join-Path $script:reporter 'Switch.psm1') -Force
    # Safety net: tests must never open a real window or show a real notification.
    Mock Start-MessageWindow -ModuleName Switch { throw 'tests must not open the message window' }
    Mock Show-SwitchToast -ModuleName Switch { }
    $script:origProfile = $env:USERPROFILE
    $script:base = 'https://github.com/josephnashat/claude-team-monitor/archive/refs/tags/reporter-v'
    $script:sha = 'AB' * 32
    $script:now = [datetime]'2026-12-10T12:00:00Z'

    # Every side effect is a fake that records what it was asked to do.
    function script:New-UpdateFakes {
        param([string]$Declared = '99.0.0', [string]$Hash = $script:sha, [int[]]$ExitCodes = @(0, 0, 0), [switch]$DownloadThrows)
        $f = @{ Events = New-Object Collections.Generic.List[string]; Calls = New-Object Collections.Generic.List[object] }
        $ev = $f.Events; $calls = $f.Calls
        $codes = New-Object Collections.Generic.Queue[int]
        foreach ($c in $ExitCodes) { $codes.Enqueue($c) }
        $throws = [bool]$DownloadThrows
        $f.Download = { param($Url, $Path) $ev.Add("download:$Url"); if ($throws) { throw 'offline' }; [IO.File]::WriteAllText($Path, 'zip') }.GetNewClosure()
        $f.Hash = { param($Path) $ev.Add('hash'); return $Hash }.GetNewClosure()
        $f.Extract = {
            param($Zip, $Dest)
            $ev.Add('extract')
            $r = Join-Path $Dest 'claude-team-monitor-reporter-v99.0.0\reporter'
            New-Item -ItemType Directory -Path $r -Force | Out-Null
            [IO.File]::WriteAllText((Join-Path $r 'ClaudeMonitor.psm1'), "Set-StrictMode -Version Latest`r`n`r`n`$script:ReporterVersion = '$Declared'`r`n")
            [IO.File]::WriteAllText((Join-Path $r 'install.ps1'), 'exit 0')
        }.GetNewClosure()
        $f.RunInstall = { param($Script, $ConfigDir) $ev.Add("install:$Script|$ConfigDir"); return $codes.Dequeue() }.GetNewClosure()
        $f.Call = { param($Rpc, $Body) $calls.Add(@{ rpc = $Rpc; body = $Body }); return 'ok' }.GetNewClosure()
        return $f
    }
    function script:Invoke-Fake {
        param($Offer, $F, [string[]]$Folders = @('C:\u\.claude'), [datetime]$Now = $script:now)
        Invoke-ReporterUpdate -Offer $Offer -Download $F.Download -Hash $F.Hash -Extract $F.Extract -RunInstall $F.RunInstall -Call $F.Call -Folders $Folders -Now $Now
    }
    function script:Offer { param($Version = '99.0.0', $Sha = $script:sha) [pscustomobject]@{ version = $Version; sha256 = $Sha } }
}

AfterAll {
    $env:USERPROFILE = $script:origProfile
    Remove-Item Env:\CLAUDE_MONITOR_HOME -ErrorAction SilentlyContinue
}

Describe 'Update.psm1' {
BeforeEach {
    $script:up = Join-Path $TestDrive ('user-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $script:up -Force | Out-Null
    $env:USERPROFILE = $script:up
    $env:CLAUDE_MONITOR_HOME = Join-Path $script:up 'monitor'
    New-Item -ItemType Directory -Path $env:CLAUDE_MONITOR_HOME -Force | Out-Null
}

Describe 'release helpers' {
    It 'accepts only x.y.z versions' {
        foreach ($v in '1.2.0', '10.0.123', '0.0.1') { Test-ReleaseVersion $v | Should -BeTrue }
        foreach ($v in 'v1.2.0', '1.2', '1.2.0.0', '1.2.0 ', "1.2.0`n", '1.2.0;calc', '../1.2.0', '', $null, '1.a.0', ('1' * 12 + '.0.0'), ([string][char]0x0661 + '.2.0')) { Test-ReleaseVersion $v | Should -BeFalse }
    }
    It 'compares versions by number, not text' {
        Compare-ReleaseVersion '1.10.0' '1.9.0' | Should -Be 1
        Compare-ReleaseVersion '2.0.0' '1.99.99' | Should -Be 1
        Compare-ReleaseVersion '1.2.0' '1.2.0' | Should -Be 0
        Compare-ReleaseVersion '1.2.0' '1.2.1' | Should -Be -1
        Compare-ReleaseVersion '0.9.9' '1.0.0' | Should -Be -1
    }
    It 'builds the download URL from the fixed repository and the version only' {
        Get-ReleaseUrl '1.3.0' | Should -BeExactly ($script:base + '1.3.0.zip')
        { Get-ReleaseUrl '1.3.0/../../x' } | Should -Throw
    }
    It 'reads the declared version of a ClaudeMonitor.psm1' {
        $p = Join-Path $TestDrive 'cm.psm1'
        [IO.File]::WriteAllText($p, "Set-StrictMode -Version Latest`r`n`r`n`$script:ReporterVersion = '1.3.0'`r`n`$script:MaxStr = 500")
        Get-DeclaredVersion $p | Should -BeExactly '1.3.0'
        [IO.File]::WriteAllText($p, "# `$script:ReporterVersion = '1.3.0' in a comment only")
        Get-DeclaredVersion $p | Should -BeNullOrEmpty
        Get-DeclaredVersion (Join-Path $TestDrive 'missing.psm1') | Should -BeNullOrEmpty
    }
    It 'reads this reporter''s own version' {
        Get-ReporterVersion | Should -BeExactly (Get-DeclaredVersion (Join-Path $script:reporter 'ClaudeMonitor.psm1'))
    }
    It 'finds reporter\ one level below the extracted folder' {
        $root = Join-Path $TestDrive ('x-' + [guid]::NewGuid().ToString('N'))
        Find-ExtractedReporter $root | Should -BeNullOrEmpty
        $r = Join-Path $root 'claude-team-monitor-reporter-v1.3.0\reporter'
        New-Item -ItemType Directory -Path $r -Force | Out-Null
        Find-ExtractedReporter $root | Should -BeNullOrEmpty
        [IO.File]::WriteAllText((Join-Path $r 'ClaudeMonitor.psm1'), 'x')
        Find-ExtractedReporter $root | Should -Be $r
        # Two candidates: ambiguous, none is used.
        $r2 = Join-Path $root 'other\reporter'
        New-Item -ItemType Directory -Path $r2 -Force | Out-Null
        [IO.File]::WriteAllText((Join-Path $r2 'ClaudeMonitor.psm1'), 'x')
        Find-ExtractedReporter $root | Should -BeNullOrEmpty
    }
    It 'hashes a file with SHA-256 as lower-case hex' {
        $p = Join-Path $TestDrive 'abc.txt'
        [IO.File]::WriteAllBytes($p, [Text.Encoding]::ASCII.GetBytes('abc'))
        Get-FileSha256 $p | Should -BeExactly 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad'
    }
    It 'builds the install command line with quoted paths' {
        New-InstallArguments -Script 'C:\a b\reporter\install.ps1' -ConfigDir 'C:\Users\x y\.claude' |
            Should -BeExactly '-NoProfile -ExecutionPolicy Bypass -File "C:\a b\reporter\install.ps1" -Silent -SkipTestCall -ConfigDir "C:\Users\x y\.claude"'
        New-InstallArguments -Script 'C:\t\install.ps1' -ConfigDir 'D:\' |
            Should -BeExactly '-NoProfile -ExecutionPolicy Bypass -File "C:\t\install.ps1" -Silent -SkipTestCall -ConfigDir "D:\\"'
        New-InstallArguments -Script 'C:\t\install.ps1' |
            Should -BeExactly '-NoProfile -ExecutionPolicy Bypass -File "C:\t\install.ps1" -Silent -SkipTestCall'
    }
}

Describe 'Invoke-ReporterUpdate' {
    It 'does nothing without an offer' {
        $f = New-UpdateFakes
        Invoke-Fake $null $f
        $f.Events.Count | Should -Be 0
        $f.Calls.Count | Should -Be 0
    }
    It 'does nothing for a lower or equal version' {
        foreach ($v in (Get-ReporterVersion), '1.1.9', '0.0.1') {
            $f = New-UpdateFakes
            Invoke-Fake (Offer $v) $f
            $f.Events.Count | Should -Be 0
            $f.Calls.Count | Should -Be 0
        }
    }
    It 'does nothing for a malformed version or fingerprint' {
        $offers = @(
            (Offer 'v99.0.0'), (Offer '99.0'), (Offer '99.0.0/../x'), (Offer 99),
            (Offer '99.0.0' ('ab' * 31)), (Offer '99.0.0' ('zz' * 32)), (Offer '99.0.0' $null), (Offer '99.0.0' (('ab' * 32) + "`n")),
            [pscustomobject]@{ version = '99.0.0' }, 'text')
        foreach ($o in $offers) {
            $f = New-UpdateFakes
            Invoke-Fake $o $f
            $f.Events.Count | Should -Be 0
            $f.Calls.Count | Should -Be 0
        }
    }
    It 'downloads only from the fixed repository URL, ignoring any URL in the offer' {
        $f = New-UpdateFakes
        $o = [pscustomobject]@{ version = '99.0.0'; sha256 = $script:sha; url = 'https://evil.example/x.zip'; command = 'calc' }
        Invoke-Fake $o $f
        $f.Events[0] | Should -BeExactly ('download:' + $script:base + '99.0.0.zip')
    }
    It 'reports a hash mismatch and never extracts or installs' {
        $f = New-UpdateFakes -Hash ('cd' * 32)
        Invoke-Fake (Offer) $f
        @($f.Events) | Should -Be @(('download:' + $script:base + '99.0.0.zip'), 'hash')
        $f.Calls.Count | Should -Be 1
        $f.Calls[0].rpc | Should -Be 'update_result'
        $f.Calls[0].body.p_version | Should -Be '99.0.0'
        $f.Calls[0].body.p_status | Should -Be 'failed'
        $f.Calls[0].body.p_reason | Should -Be 'hash_mismatch'
    }
    It 'compares the fingerprint case-insensitively' {
        $f = New-UpdateFakes -Hash $script:sha.ToLowerInvariant()
        Invoke-Fake (Offer) $f
        $f.Calls[0].body.p_status | Should -Be 'ok'
    }
    It 'reports download_failed when the download fails' {
        $f = New-UpdateFakes -DownloadThrows
        Invoke-Fake (Offer) $f
        @($f.Events | Where-Object { $_ -notlike 'download:*' }).Count | Should -Be 0
        $f.Calls[0].body.p_reason | Should -Be 'download_failed'
    }
    It 'reports a version mismatch when the extracted reporter declares another version' {
        $f = New-UpdateFakes -Declared '98.0.0'
        Invoke-Fake (Offer) $f
        @($f.Events | Where-Object { $_ -like 'install:*' }).Count | Should -Be 0
        $f.Calls[0].body.p_status | Should -Be 'failed'
        $f.Calls[0].body.p_reason | Should -Be 'version_mismatch'
    }
    It 'runs the extracted install.ps1 once per normal folder and reports ok' {
        $f = New-UpdateFakes
        Invoke-Fake (Offer) $f -Folders @('C:\u\.claude', 'D:\work\.claude')
        $inst = @($f.Events | Where-Object { $_ -like 'install:*' })
        $inst.Count | Should -Be 2
        $inst[0] | Should -Match '^install:.*\\update\\[^\\]+\\x\\claude-team-monitor-reporter-v99\.0\.0\\reporter\\install\.ps1\|C:\\u\\\.claude$'
        $inst[1] | Should -Match '\|D:\\work\\\.claude$'
        $f.Calls.Count | Should -Be 1
        $f.Calls[0].body.p_status | Should -Be 'ok'
        $f.Calls[0].body.Contains('p_reason') | Should -BeTrue
        $f.Calls[0].body.p_reason | Should -BeNullOrEmpty
    }
    It 'reports install_failed on a non-zero install exit and stops there' {
        $f = New-UpdateFakes -ExitCodes @(1, 0)
        Invoke-Fake (Offer) $f -Folders @('C:\u\.claude', 'D:\work\.claude')
        @($f.Events | Where-Object { $_ -like 'install:*' }).Count | Should -Be 1
        $f.Calls[0].body.p_reason | Should -Be 'install_failed'
    }
    It 'cleans the download folder after success and after failure' {
        $f = New-UpdateFakes
        Invoke-Fake (Offer) $f
        Test-Path (Join-Path $env:CLAUDE_MONITOR_HOME 'update') | Should -BeFalse
        $f = New-UpdateFakes -Hash ('cd' * 32)
        Invoke-Fake (Offer) $f -Now $script:now.AddHours(2)
        Test-Path (Join-Path $env:CLAUDE_MONITOR_HOME 'update') | Should -BeFalse
    }
    It 'skips a version that failed within the hour, retries after it, and does not block another version' {
        $f = New-UpdateFakes -Hash ('cd' * 32)
        Invoke-Fake (Offer) $f
        $f.Calls.Count | Should -Be 1
        Invoke-Fake (Offer) $f -Now $script:now.AddMinutes(59)
        $f.Calls.Count | Should -Be 1
        Invoke-Fake (Offer '99.0.1') $f -Now $script:now.AddMinutes(1)
        $f.Calls.Count | Should -Be 2
        Invoke-Fake (Offer) $f -Now $script:now.AddMinutes(61)
        $f.Calls.Count | Should -Be 3
    }
    It 'records attempts in state\update.json and logs only version and result' {
        $f = New-UpdateFakes -Hash ('cd' * 32)
        Invoke-Fake (Offer) $f
        $j = Get-Content -LiteralPath (Join-Path $env:CLAUDE_MONITOR_HOME 'state\update.json') -Raw | ConvertFrom-Json
        $j.version | Should -Be '99.0.0'
        $j.status | Should -Be 'failed'
        $j.reason | Should -Be 'hash_mismatch'
        $log = Get-Content -LiteralPath (Join-Path $env:CLAUDE_MONITOR_HOME 'reporter.log') -Raw
        $log | Should -Match 'update 99\.0\.0: failed \(hash_mismatch\)'
        $log | Should -Not -Match ([regex]::Escape($script:sha))
        $log | Should -Not -Match 'https?:'
    }
    It 'never throws when the result call fails' {
        $f = New-UpdateFakes
        $f.Call = { param($Rpc, $Body) throw 'offline' }
        { Invoke-Fake (Offer) $f } | Should -Not -Throw
    }
}

Describe 'Invoke-SwitchPoll and updates' {
    It 'passes the offer to the updater after the requests' {
        $script:seq = New-Object Collections.Generic.List[string]
        $script:gotOffer = $null
        $call = { param($Rpc, $Body) $script:seq.Add($Rpc); if ($Rpc -eq 'next_switch') { return [pscustomobject]@{ requests = @(); logins_due = $false; update = [pscustomobject]@{ version = '99.0.0'; sha256 = $script:sha } } }; 'ok' }
        Invoke-SwitchPoll -Call $call -Run { param($ConfigDir) @{ ExitCode = 1; Output = '' } } -Now $script:now -Update { param($Offer, $Call) $script:seq.Add('update'); $script:gotOffer = $Offer }
        @($script:seq) | Should -Be @('next_switch', 'update')
        $script:gotOffer.version | Should -Be '99.0.0'
    }
    It 'does not call the updater without an offer' {
        $script:updated = $false
        $call = { param($Rpc, $Body) if ($Rpc -eq 'next_switch') { return [pscustomobject]@{ requests = @(); logins_due = $false } }; 'ok' }
        Invoke-SwitchPoll -Call $call -Run { param($ConfigDir) @{ ExitCode = 1; Output = '' } } -Now $script:now -Update { param($Offer, $Call) $script:updated = $true }
        $script:updated | Should -BeFalse
    }
}
}
