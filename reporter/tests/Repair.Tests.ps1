BeforeAll {
    Import-Module (Join-Path (Split-Path -Parent $PSScriptRoot) 'ClaudeMonitor.psm1') -Force
}

Describe 'Invoke-SwitchTaskRepair' {
    BeforeEach {
        $env:CLAUDE_MONITOR_HOME = Join-Path $TestDrive ('home-' + [guid]::NewGuid().ToString('N'))
        $script:calls = [Collections.Generic.List[string]]::new()
        $script:exists = { $script:calls.Add('exists'); $true }
        $script:start = { $script:calls.Add('start') }
        $script:register = { $script:calls.Add('register') }
        $script:now = [datetime]::new(2026, 12, 13, 12, 0, 0, [DateTimeKind]::Utc)
    }
    AfterEach { Remove-Item Env:\CLAUDE_MONITOR_HOME -ErrorAction SilentlyContinue }

    It 'does nothing before the background check has ever run' {
        Invoke-SwitchTaskRepair -Now $now -Exists $exists -Start $start -Register $register | Should -Be 'skipped'
        $calls.Count | Should -Be 0
    }
    It 'does nothing while the check ran in the last 10 minutes' {
        Save-PollStamp -Now $now.AddMinutes(-9)
        Invoke-SwitchTaskRepair -Now $now -Exists $exists -Start $start -Register $register | Should -Be 'ok'
        $calls.Count | Should -Be 0
    }
    It 'starts the task when the check stopped, and logs it' {
        Save-PollStamp -Now $now.AddMinutes(-30)
        Invoke-SwitchTaskRepair -Now $now -Exists $exists -Start $start -Register $register | Should -Be 'started'
        $calls -join ',' | Should -Be 'exists,start'
        Get-Content (Join-Path $env:CLAUDE_MONITOR_HOME 'reporter.log') -Raw | Should -Match 'repair: background check had stopped'
    }
    It 'registers the task again when it is missing' {
        Save-PollStamp -Now $now.AddHours(-3)
        $missing = { $script:calls.Add('exists'); $false }
        Invoke-SwitchTaskRepair -Now $now -Exists $missing -Start $start -Register $register | Should -Be 'registered'
        $calls -join ',' | Should -Be 'exists,register'
    }
    It 'tries at most once per 10 minutes' {
        Save-PollStamp -Now $now.AddMinutes(-30)
        Invoke-SwitchTaskRepair -Now $now -Exists $exists -Start $start -Register $register | Should -Be 'started'
        Invoke-SwitchTaskRepair -Now $now.AddMinutes(5) -Exists $exists -Start $start -Register $register | Should -Be 'skipped'
        Invoke-SwitchTaskRepair -Now $now.AddMinutes(11) -Exists $exists -Start $start -Register $register | Should -Be 'started'
        @($calls | Where-Object { $_ -eq 'start' }).Count | Should -Be 2
    }
    It 'returns failed instead of throwing' {
        Save-PollStamp -Now $now.AddMinutes(-30)
        Invoke-SwitchTaskRepair -Now $now -Exists { throw 'boom' } -Start $start -Register $register | Should -Be 'failed'
    }
    It 'never touches the real Task Scheduler in tests unless -Start is given' {
        Save-PollStamp -Now $now.AddMinutes(-30)
        Invoke-SwitchTaskRepair -Now $now | Should -Be 'skipped'
    }
}
