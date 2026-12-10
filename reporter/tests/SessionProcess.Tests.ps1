BeforeAll {
    Import-Module (Join-Path (Split-Path -Parent $PSScriptRoot) 'ClaudeMonitor.psm1') -Force
    $script:t0 = [datetime]::SpecifyKind([datetime]'2026-12-09T10:00:00', 'Utc')
}

AfterAll { Remove-Item Env:\CLAUDE_MONITOR_HOME -ErrorAction SilentlyContinue }

function script:Set-TestHome { $env:CLAUDE_MONITOR_HOME = Join-Path $TestDrive ('home-' + [guid]::NewGuid().ToString('N')) }

# A fake process table: pid -> @{ Name; Parent; Created }.
function script:New-FakeLookup {
    param([hashtable]$Table)
    return { param($ProcId) $e = $Table[[int]$ProcId]; if ($e) { [pscustomobject]@{ Name = $e.Name; ParentProcessId = $e.Parent; CreationDate = $e.Created } } }.GetNewClosure()
}

Describe 'Find-ClaudeProcess' {
    It 'finds claude.exe up the parent chain powershell -> cmd -> claude' {
        $table = @{
            100 = @{ Name = 'powershell.exe'; Parent = 200; Created = $script:t0.AddSeconds(3) }
            200 = @{ Name = 'cmd.exe'; Parent = 300; Created = $script:t0.AddSeconds(2) }
            300 = @{ Name = 'claude.exe'; Parent = 400; Created = $script:t0 }
        }
        $r = Find-ClaudeProcess -StartPid 100 -GetProcess (New-FakeLookup $table)
        $r.pid | Should -Be 300
        $r.started | Should -Be '2026-12-09T10:00:00.0000000Z'
    }
    It 'accepts node.exe' {
        $table = @{ 1 = @{ Name = 'powershell.exe'; Parent = 2; Created = $script:t0 }; 2 = @{ Name = 'node.exe'; Parent = 0; Created = $script:t0 } }
        (Find-ClaudeProcess -StartPid 1 -GetProcess (New-FakeLookup $table)).pid | Should -Be 2
    }
    It 'returns $null when there is no claude within 6 levels' {
        $table = @{}
        foreach ($i in 1..10) { $table[$i] = @{ Name = 'cmd.exe'; Parent = $i + 1; Created = $script:t0 } }
        $table[8] = @{ Name = 'claude.exe'; Parent = 9; Created = $script:t0 }
        Find-ClaudeProcess -StartPid 1 -GetProcess (New-FakeLookup $table) | Should -BeNullOrEmpty
    }
    It 'returns $null when the lookup fails' {
        Find-ClaudeProcess -StartPid 1 -GetProcess { param($ProcId) throw 'boom' } | Should -BeNullOrEmpty
    }
}

Describe 'Save-SessionProcess / Get-SessionProcess' {
    BeforeEach { Set-TestHome }
    It 'round-trips and keeps existing keys' {
        $acct = @{ email = 'a@b.com'; uuid = 'u-1' }
        Save-SessionAccount -SessionId 'sess-1' -Account $acct
        Save-SessionProcess -SessionId 'sess-1' -Process @{ pid = 300; started = '2026-12-09T10:00:00.0000000Z' }
        $p = Get-SessionProcess -SessionId 'sess-1'
        $p.pid | Should -Be 300
        $p.started | Should -Be '2026-12-09T10:00:00.0000000Z'
        (Get-SessionAccount -SessionId 'sess-1').email | Should -Be 'a@b.com'
    }
    It 'returns $null when nothing is saved' {
        Get-SessionProcess -SessionId 'none' | Should -BeNullOrEmpty
    }
    It 'survives a statusline state rewrite' {
        Save-SessionProcess -SessionId 'sess-2' -Process @{ pid = 7; started = '2026-12-09T10:00:00.0000000Z' }
        $payload = @{ event = 'prompt'; session = @{ model = 'm'; title = 't'; project = 'p' }; limits = @{} }
        Test-ShouldSend -SessionId 'sess-2' -Payload $payload | Out-Null
        (Get-SessionProcess -SessionId 'sess-2').pid | Should -Be 7
    }
}

Describe 'Stop-SessionProcess' {
    BeforeEach {
        Set-TestHome
        Save-SessionProcess -SessionId 's' -Process @{ pid = 300; started = '2026-12-09T10:00:00.0000000Z' }
        $script:stops = [System.Collections.ArrayList]::new()
        $script:stopper = { param($ProcId) [void]$script:stops.Add($ProcId) }
    }
    It 'stops a live process with the same start time' {
        $table = @{ 300 = @{ Name = 'claude.exe'; Parent = 1; Created = $script:t0 } }
        $stops = $script:stops
        $stopper = { param($ProcId) [void]$stops.Add($ProcId); $table.Remove([int]$ProcId) }.GetNewClosure()
        Stop-SessionProcess -SessionId 's' -GetProcess (New-FakeLookup $table) -Stop $stopper -WaitSeconds 0 | Should -Be 'stopped'
        $script:stops.Count | Should -Be 1
        $script:stops[0] | Should -Be 300
    }
    It 'reports still_running when the process outlives the stop' {
        $lookup = New-FakeLookup @{ 300 = @{ Name = 'claude.exe'; Parent = 1; Created = $script:t0 } }
        Stop-SessionProcess -SessionId 's' -GetProcess $lookup -Stop $script:stopper -WaitSeconds 0 | Should -Be 'still_running'
        $script:stops.Count | Should -Be 1
    }
    It 'reports still_running when the stop throws and the process lives on' {
        $lookup = New-FakeLookup @{ 300 = @{ Name = 'claude.exe'; Parent = 1; Created = $script:t0 } }
        Stop-SessionProcess -SessionId 's' -GetProcess $lookup -Stop { param($ProcId) throw 'access denied' } -WaitSeconds 0 | Should -Be 'still_running'
    }
    It 'never stops a reused PID with a different start time' {
        $lookup = New-FakeLookup @{ 300 = @{ Name = 'notepad.exe'; Parent = 1; Created = $script:t0.AddHours(5) } }
        Stop-SessionProcess -SessionId 's' -GetProcess $lookup -Stop $script:stopper -WaitSeconds 0 | Should -Be 'not_running'
        $script:stops.Count | Should -Be 0
    }
    It 'reports not_running when the PID is gone' {
        Stop-SessionProcess -SessionId 's' -GetProcess (New-FakeLookup @{}) -Stop $script:stopper -WaitSeconds 0 | Should -Be 'not_running'
        $script:stops.Count | Should -Be 0
    }
    It 'reports not_running when nothing was saved' {
        Stop-SessionProcess -SessionId 'other' -GetProcess (New-FakeLookup @{}) -Stop $script:stopper -WaitSeconds 0 | Should -Be 'not_running'
    }
}

Describe 'Test-SessionRunning' {
    It 'is true only for the recorded pid with the recorded start time' {
        Set-TestHome
        Save-SessionProcess -SessionId 'sess-1' -Process @{ pid = 300; started = '2026-12-09T10:00:00.0000000Z' }
        Test-SessionRunning -SessionId 'sess-1' -GetProcess (New-FakeLookup @{ 300 = @{ Name = 'claude.exe'; Parent = 0; Created = $script:t0 } }) | Should -BeTrue
        Test-SessionRunning -SessionId 'sess-1' -GetProcess (New-FakeLookup @{ 300 = @{ Name = 'claude.exe'; Parent = 0; Created = $script:t0.AddMinutes(9) } }) | Should -BeFalse
        Test-SessionRunning -SessionId 'sess-1' -GetProcess (New-FakeLookup @{}) | Should -BeFalse
        Test-SessionRunning -SessionId 'other' -GetProcess (New-FakeLookup @{}) | Should -BeFalse
    }
}
