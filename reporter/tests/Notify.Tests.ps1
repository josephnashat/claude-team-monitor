BeforeAll {
    $script:reporter = Split-Path -Parent $PSScriptRoot

    # Quotes one argument for a Windows command line (MSVCRT / CommandLineToArgvW rules), the way
    # Git Bash and .NET pass argv to a child process, so the value arrives unchanged.
    function script:ConvertTo-WinArg {
        param([string]$Value)
        $sb = New-Object Text.StringBuilder
        [void]$sb.Append('"')
        $bs = 0
        foreach ($ch in $Value.ToCharArray()) {
            if ($ch -eq [char]92) { $bs++; continue }
            if ($ch -eq '"') { [void]$sb.Append([string][char]92 * ($bs * 2 + 1)); [void]$sb.Append('"') }
            else { [void]$sb.Append([string][char]92 * $bs); [void]$sb.Append($ch) }
            $bs = 0
        }
        [void]$sb.Append([string][char]92 * ($bs * 2))
        [void]$sb.Append('"')
        return $sb.ToString()
    }

    function script:New-NotifyHome {
        param([string]$Url = 'http://127.0.0.1:9')
        $h = Join-Path $TestDrive ('home-' + [guid]::NewGuid().ToString('N'))
        $cfgDir = Join-Path $h 'claudecfg'
        New-Item -ItemType Directory $cfgDir -Force | Out-Null
        '{"oauthAccount":{"emailAddress":"alice@example.com","accountUuid":"u-1"}}' | Set-Content (Join-Path $cfgDir '.claude.json')
        $c = [ordered]@{ supabase_url = $Url; anon_key = 'anon-key'; device_token = 'cam_tok'; config_dir = $cfgDir }
        [IO.File]::WriteAllText((Join-Path $h 'config.json'), ($c | ConvertTo-Json), (New-Object Text.UTF8Encoding $false))
        [pscustomobject]@{ Home = $h; Cfg = $cfgDir }
    }

    # Starts notify.ps1 in a real child powershell (as Claude would) and, when -Reply is given,
    # answers its single request from a local listener with that JSON body.
    function script:Invoke-Notify {
        param($H, [string]$Message, [string]$Condition, [string]$Reply, [hashtable]$Env = @{}, [string]$WorkDir, [int]$Port = 0, [string]$To)
        $psi = New-Object Diagnostics.ProcessStartInfo
        $psi.FileName = 'powershell.exe'
        $a = '-NoProfile -ExecutionPolicy Bypass -File ' + (ConvertTo-WinArg (Join-Path $script:reporter 'notify.ps1')) + ' -Message ' + (ConvertTo-WinArg $Message)
        if ($PSBoundParameters.ContainsKey('Condition')) { $a += ' -Condition ' + (ConvertTo-WinArg $Condition) }
        if ($PSBoundParameters.ContainsKey('To')) { $a += ' -To ' + (ConvertTo-WinArg $To) }
        $psi.Arguments = $a
        $psi.UseShellExecute = $false
        $psi.RedirectStandardInput = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
        if ($WorkDir) { $psi.WorkingDirectory = $WorkDir }
        foreach ($k in 'CLAUDE_CONFIG_DIR', 'CLAUDE_PROJECT_DIR') { $psi.EnvironmentVariables.Remove($k) }
        $psi.EnvironmentVariables['CLAUDE_MONITOR_HOME'] = $H.Home
        $psi.EnvironmentVariables['CLAUDE_CONFIG_DIR'] = $H.Cfg
        foreach ($k in $Env.Keys) { $psi.EnvironmentVariables[$k] = $Env[$k] }

        $l = $null; $req = $null
        if ($Port) {
            $l = New-Object Net.HttpListener
            $l.Prefixes.Add("http://127.0.0.1:$Port/")
            $l.Start()
        }
        try {
            $ctxTask = if ($l) { $l.GetContextAsync() } else { $null }
            $p = [Diagnostics.Process]::Start($psi)
            $p.StandardInput.Close()
            $outTask = $p.StandardOutput.ReadToEndAsync()
            $errTask = $p.StandardError.ReadToEndAsync()
            if ($ctxTask) {
                if ($ctxTask.Wait(20000)) {
                    $c = $ctxTask.Result
                    $ms = New-Object IO.MemoryStream
                    $c.Request.InputStream.CopyTo($ms)
                    $raw = $ms.ToArray()
                    $req = [pscustomobject]@{
                        Path = $c.Request.Url.AbsolutePath; Method = $c.Request.HttpMethod
                        ContentType = $c.Request.ContentType
                        ApiKey = $c.Request.Headers['apikey']; Auth = $c.Request.Headers['Authorization']
                        Raw = $raw; Body = ([Text.Encoding]::UTF8.GetString($raw) | ConvertFrom-Json)
                    }
                    $resp = [Text.Encoding]::UTF8.GetBytes($Reply)
                    $c.Response.ContentType = 'application/json'
                    $c.Response.OutputStream.Write($resp, 0, $resp.Length)
                    $c.Response.OutputStream.Close()
                }
            }
            $p.WaitForExit(30000) | Out-Null
        } finally { if ($l) { $l.Stop() } }
        [pscustomobject]@{ Out = $outTask.Result; Err = $errTask.Result; Code = $p.ExitCode; Req = $req }
    }

    function script:New-Port { Get-Random -Minimum 20000 -Maximum 60000 }
}

Describe 'notify.ps1' {
    It 'posts account, project, text and condition to rpc/notify and prints "Notification sent."' {
        $port = New-Port
        $h = New-NotifyHome "http://127.0.0.1:$port/"
        $r = Invoke-Notify $h -Message 'tests are green' -Condition 'all tests pass' -Reply '"ok"' -Port $port -Env @{ CLAUDE_PROJECT_DIR = 'C:\work\my-app' }
        $r.Req | Should -Not -BeNullOrEmpty
        $r.Req.Method | Should -Be 'POST'
        $r.Req.Path | Should -Be '/rest/v1/rpc/notify'
        $r.Req.ApiKey | Should -Be 'anon-key'
        $r.Req.Auth | Should -Be 'Bearer anon-key'
        $r.Req.ContentType | Should -Be 'application/json; charset=utf-8'
        $r.Req.Body.p_token | Should -Be 'cam_tok'
        $r.Req.Body.p_payload.account.email | Should -Be 'alice@example.com'
        $r.Req.Body.p_payload.project | Should -Be 'my-app'
        $r.Req.Body.p_payload.text | Should -Be 'tests are green'
        $r.Req.Body.p_payload.condition | Should -Be 'all tests pass'
        $r.Out | Should -BeExactly ("Notification sent." + [Environment]::NewLine)
        $r.Code | Should -Be 0
    }
    It 'sends condition null without -Condition and takes the project from the current folder' {
        $port = New-Port
        $h = New-NotifyHome "http://127.0.0.1:$port"
        $wd = Join-Path $TestDrive 'some-project'
        New-Item -ItemType Directory $wd -Force | Out-Null
        $r = Invoke-Notify $h -Message 'hello' -Reply '"ok"' -Port $port -WorkDir $wd
        $r.Req.Body.p_payload.PSObject.Properties['condition'] | Should -Not -BeNullOrEmpty
        $r.Req.Body.p_payload.condition | Should -BeNullOrEmpty
        $r.Req.Body.p_payload.project | Should -Be 'some-project'
        $r.Code | Should -Be 0
    }
    It 'sends account null when no Claude account is signed in' {
        $port = New-Port
        $h = New-NotifyHome "http://127.0.0.1:$port"
        Remove-Item (Join-Path $h.Cfg '.claude.json')
        $r = Invoke-Notify $h -Message 'hello' -Reply '"ok"' -Port $port
        $r.Req.Body.p_payload.PSObject.Properties['account'] | Should -Not -BeNullOrEmpty
        $r.Req.Body.p_payload.account | Should -BeNullOrEmpty
        $r.Code | Should -Be 0
    }
    It 'prints "Notification not sent: rate_limited" and exits 1' {
        $port = New-Port
        $h = New-NotifyHome "http://127.0.0.1:$port"
        $r = Invoke-Notify $h -Message 'hello' -Reply '"rate_limited"' -Port $port
        $r.Out | Should -BeExactly ("Notification not sent: rate_limited" + [Environment]::NewLine)
        $r.Code | Should -Be 1
    }
    It 'delivers quotes, $, backticks, a leading dash and non-ASCII text byte-exact' {
        $port = New-Port
        $h = New-NotifyHome "http://127.0.0.1:$port"
        $arabic = -join ([char[]](0x0645, 0x0631, 0x062D, 0x0628, 0x0627))
        $emoji = [char]::ConvertFromUtf32(0x1F680)
        $msg = "-it's ""done"" `$env:USERNAME `$(whoami) ``n back\slash\ /tmp & | < > % ! " + $arabic + ' ' + $emoji
        $cond = "build 'x' ""ok"" `$y ``z " + $arabic
        $r = Invoke-Notify $h -Message $msg -Condition $cond -Reply '"ok"' -Port $port
        $r.Req.Body.p_payload.text | Should -BeExactly $msg
        $r.Req.Body.p_payload.condition | Should -BeExactly $cond
        # The body is UTF-8 on the wire: the raw bytes hold the text's UTF-8 encoding (no ? replacement).
        $raw = [Text.Encoding]::UTF8.GetString($r.Req.Raw)
        $raw.Contains('?') | Should -BeFalse
        $r.Code | Should -Be 0
    }
    It 'keeps the developer''s own line breaks in the message' {
        $port = New-Port
        $h = New-NotifyHome "http://127.0.0.1:$port"
        $msg = "line one`nline two`r`nline three"
        $r = Invoke-Notify $h -Message $msg -Reply '"ok"' -Port $port
        $r.Req.Body.p_payload.text | Should -BeExactly $msg
        $r.Code | Should -Be 0
    }
    It 'never writes the message text to reporter.log' {
        $h = New-NotifyHome 'http://127.0.0.1:9'
        $r = Invoke-Notify $h -Message 'SECRET-MARKER-TEXT' -Condition 'COND-MARKER'
        $r.Code | Should -Be 1
        $r.Out | Should -Match '^Notification not sent: '
        @($r.Out.Trim() -split "`n").Count | Should -Be 1
        $log = Join-Path $h.Home 'reporter.log'
        Test-Path $log | Should -BeTrue
        $t = Get-Content $log -Raw
        $t | Should -Match 'notify'
        $t | Should -Not -Match 'SECRET-MARKER-TEXT'
        $t | Should -Not -Match 'COND-MARKER'
    }
    It 'refuses a message over 500 characters without sending' {
        $h = New-NotifyHome 'http://127.0.0.1:9'
        $r = Invoke-Notify $h -Message ('a' * 501)
        $r.Out | Should -BeExactly ("Notification not sent: message too long (max 500 characters)" + [Environment]::NewLine)
        $r.Code | Should -Be 1
    }
    It 'refuses a condition over 200 characters without sending' {
        $h = New-NotifyHome 'http://127.0.0.1:9'
        $r = Invoke-Notify $h -Message 'hello' -Condition ('c' * 201)
        $r.Out | Should -BeExactly ("Notification not sent: condition too long (max 200 characters)" + [Environment]::NewLine)
        $r.Code | Should -Be 1
    }
    It 'sends a message of exactly 500 characters (an emoji counts as one) and a 200-character condition' {
        $port = New-Port
        $h = New-NotifyHome "http://127.0.0.1:$port"
        $msg = ('a' * 499) + [char]::ConvertFromUtf32(0x1F680)
        $r = Invoke-Notify $h -Message $msg -Condition ('c' * 200) -Reply '"ok"' -Port $port
        $r.Req.Body.p_payload.text | Should -BeExactly $msg
        $r.Code | Should -Be 0
    }
    It 'sends no "to" without -To (the owner, as before)' {
        $port = New-Port
        $h = New-NotifyHome "http://127.0.0.1:$port"
        $r = Invoke-Notify $h -Message 'hello' -Reply '"ok"' -Port $port
        $r.Req.Body.p_payload.PSObject.Properties['to'] | Should -BeNullOrEmpty
        $r.Code | Should -Be 0
    }
    It 'passes -To through as "to"' {
        $port = New-Port
        $h = New-NotifyHome "http://127.0.0.1:$port"
        $r = Invoke-Notify $h -Message 'hello' -To '11111111-2222-3333-4444-555555555555' -Reply '"ok"' -Port $port
        $r.Req.Body.p_payload.to | Should -BeExactly '11111111-2222-3333-4444-555555555555'
        $r.Req.Body.p_payload.text | Should -BeExactly 'hello'
        $r.Out | Should -BeExactly ("Notification sent." + [Environment]::NewLine)
        $r.Code | Should -Be 0
    }
    It 'prints the line for <answer>' -ForEach @(
        @{ answer = 'ok_no_chat'; line = 'Notification sent as a pop-up on that PC (no Telegram chat is linked to it).'; code = 0 }
        @{ answer = 'no_chat'; line = 'Notification not sent: no Telegram chat is linked to this PC.'; code = 1 }
        @{ answer = 'unknown_pc'; line = 'Notification not sent: unknown_pc'; code = 1 }
    ) {
        $port = New-Port
        $h = New-NotifyHome "http://127.0.0.1:$port"
        $r = Invoke-Notify $h -Message 'hello' -To '11111111-2222-3333-4444-555555555555' -Reply ('"' + $answer + '"') -Port $port
        $r.Out | Should -BeExactly ($line + [Environment]::NewLine)
        $r.Code | Should -Be $code
    }
    It 'reports a missing config.json without sending' {
        $h = New-NotifyHome
        Remove-Item (Join-Path $h.Home 'config.json')
        $r = Invoke-Notify $h -Message 'hello'
        $r.Out | Should -Match '^Notification not sent: '
        $r.Code | Should -Be 1
    }
}
