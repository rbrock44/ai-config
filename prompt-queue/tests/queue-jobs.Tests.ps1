BeforeAll {
    . (Join-Path $PSScriptRoot '..' 'queue-jobs.ps1')

    function New-TestQueue {
        $q = Join-Path $TestDrive ([guid]::NewGuid().ToString('n'))
        Initialize-QueueDir $q
        $q
    }
}

Describe 'Read-Job / Save-Job' {
    It 'round-trips frontmatter and body' {
        $q = New-TestQueue
        $job = New-Job -QueueDir $q -Repo blog -Path 'C:\w\blog' -Permissions ask -Prompt 'fix the footer'
        $back = Read-Job $job.Path
        $back.Meta['repo'] | Should -Be 'blog'
        $back.Meta['permissions'] | Should -Be 'ask'
        $back.Meta['status'] | Should -Be 'pending'
        (Split-JobBody $back.Body)['Prompt'] | Should -Be 'fix the footer'
    }

    It 'keeps the body when frontmatter lines also match patterns' {
        # Regression: line parsing used to overwrite $Matches and turn the prompt into "0".
        $q = New-TestQueue
        $job = New-Job -QueueDir $q -Repo none -Path 'C:\w' -Permissions allow-all -Prompt 'the real prompt'
        (Split-JobBody (Read-Job $job.Path).Body)['Prompt'] | Should -Be 'the real prompt'
    }

    It 'reads old files without new fields' {
        $q = New-TestQueue
        $path = Join-Path $q 'done' 'old.md'
        "---`ncreated: 2026-11-25T13:01:43`nrepo: blog`npath: C:\w\blog`npermissions: allow-all`nstatus: done`n---`n`nold prompt`n`n## Result`n`ndid it`n" |
            Set-Content -LiteralPath $path -NoNewline
        $job = Read-Job $path
        $job.Id | Should -Be 'old'
        $job.Meta['id'] | Should -Be 'old'
        (Split-JobBody $job.Body)['Result'] | Should -Be 'did it'
    }
}

Describe 'Job body sections' {
    It 'puts History right after the prompt and keeps Result last' {
        $job = @{ Body = "prompt text`n`n## Result`n`nall good`n" }
        Add-JobEvent -Job $job -Text 'queued'
        $keys = @((Split-JobBody $job.Body).Keys)
        $keys | Should -Be @('Prompt', 'History', 'Result')
    }

    It 'appends history entries in order' {
        $job = @{ Body = "p`n" }
        Add-JobEvent -Job $job -Text 'one'
        Add-JobEvent -Job $job -Text 'two'
        $lines = (Split-JobBody $job.Body)['History'] -split "`n"
        $lines.Count | Should -Be 2
        $lines[0] | Should -Match 'one$'
        $lines[1] | Should -Match 'two$'
    }

    It 'replaces Result' {
        $job = @{ Body = "p`n" }
        Set-JobResult -Job $job -Text 'first'
        Set-JobResult -Job $job -Text 'second'
        (Split-JobBody $job.Body)['Result'] | Should -Be 'second'
    }
}

Describe 'Find-Job' {
    BeforeAll {
        $script:q = New-TestQueue
        [void](New-Job -QueueDir $q -Repo retro-board -Path 'C:\w' -Permissions allow-all -Prompt 'a'); Start-Sleep -Milliseconds 1100
        [void](New-Job -QueueDir $q -Repo retro-old -Path 'C:\w' -Permissions allow-all -Prompt 'b'); Start-Sleep -Milliseconds 1100
        [void](New-Job -QueueDir $q -Repo blog -Path 'C:\w' -Permissions allow-all -Prompt 'c')
    }
    It 'finds by unique substring' { (Find-Job $q 'blog').Meta['repo'] | Should -Be 'blog' }
    It 'throws when ambiguous' { { Find-Job $q 'retro' } | Should -Throw '*matches 2 jobs*' }
    It 'throws when nothing matches' { { Find-Job $q 'zzz' } | Should -Throw '*No job matches*' }
}

Describe 'Set-JobStatus and claiming' {
    It 'moves the file to the folder for the status' {
        $q = New-TestQueue
        $job = New-Job -QueueDir $q -Repo none -Path 'C:\w' -Permissions allow-all -Prompt 'p'
        [void](Set-JobStatus -Job $job -Status 'running')
        $job.Folder | Should -Be 'working'
        Test-Path (Join-Path $q 'working' "$($job.Id).md") | Should -BeTrue
        [void](Set-JobStatus -Job $job -Status 'needs-input')
        $job.Folder | Should -Be 'waiting'
    }

    It 'claims the oldest pending job and records the worker' {
        $q = New-TestQueue
        $first = New-Job -QueueDir $q -Repo a -Path 'C:\w' -Permissions allow-all -Prompt 'first'; Start-Sleep -Milliseconds 1100
        [void](New-Job -QueueDir $q -Repo b -Path 'C:\w' -Permissions allow-all -Prompt 'second')
        $claimed = Invoke-JobClaim -QueueDir $q -Worker 'session:abc' -Session 'abc'
        $claimed.Id | Should -Be $first.Id
        $claimed.Meta['status'] | Should -Be 'picked-up'
        $claimed.Meta['worker'] | Should -Be 'session:abc'
        $claimed.Meta['attempts'] | Should -Be 1
    }

    It 'skips ask jobs with -SkipAsk' {
        $q = New-TestQueue
        [void](New-Job -QueueDir $q -Repo a -Path 'C:\w' -Permissions ask -Prompt 'ask me')
        Invoke-JobClaim -QueueDir $q -Worker w -SkipAsk | Should -BeNullOrEmpty
    }

    It 'returns nothing when the queue is empty' {
        Invoke-JobClaim -QueueDir (New-TestQueue) -Worker w | Should -BeNullOrEmpty
    }
}

Describe 'Answers' {
    It 'sends a needs-input job back to pending and keeps its session on claim' {
        $q = New-TestQueue
        $job = New-Job -QueueDir $q -Repo none -Path 'C:\w' -Permissions ask -Prompt 'p'
        [void](Set-JobStatus -Job $job -Status 'needs-input' -Fields @{ session = 'sess-1' })
        [void](Add-JobAnswer -Job $job -Text 'yes, go ahead')
        $job.Meta['status'] | Should -Be 'pending'
        $job.Meta['answer_pending'] | Should -Be 'true'
        Get-JobLastAnswer (Read-Job $job.Path) | Should -Be 'yes, go ahead'
        $claimed = Invoke-JobClaim -QueueDir $q -Worker runner:x:1
        $claimed.Meta['session'] | Should -Be 'sess-1'
    }

    It 'returns the most recent of several answers' {
        $job = @{ Body = "p`n`n## Answers`n`n**2026-11-27T10:00:00**`n`nfirst`n`n**2026-11-27T11:00:00**`n`nsecond`n" }
        Get-JobLastAnswer $job | Should -Be 'second'
    }

    It 'refuses to answer a job that is not waiting' {
        $q = New-TestQueue
        $job = New-Job -QueueDir $q -Repo none -Path 'C:\w' -Permissions ask -Prompt 'p'
        { Add-JobAnswer -Job $job -Text 'x' } | Should -Throw '*not needs-input*'
    }
}

Describe 'Token limits' {
    BeforeAll { $script:now = [datetime]'2026-11-27T10:00:00' }

    It 'recognises limit messages' {
        Test-LimitText 'Claude AI usage limit reached|1764273600' | Should -BeTrue
        Test-LimitText '5-hour limit reached - resets 3pm' | Should -BeTrue
        Test-LimitText 'TypeError: x is undefined' | Should -BeFalse
    }

    It 'reads an epoch reset' {
        Get-LimitResetTime 'usage limit reached|1764273600' -Now $now |
            Should -Be ([DateTimeOffset]::FromUnixTimeSeconds(1764273600).LocalDateTime)
    }
    It 'reads a clock time later today' { Get-LimitResetTime 'resets 3pm' -Now $now | Should -Be ([datetime]'2026-11-27T15:00:00') }
    It 'rolls a past clock time to tomorrow' { Get-LimitResetTime 'resets at 9:30 AM' -Now $now | Should -Be ([datetime]'2026-11-28T09:30:00') }
    It 'reads a duration' { Get-LimitResetTime 'resets in 2h 15m' -Now $now | Should -Be ([datetime]'2026-11-27T12:15:00') }
    It 'reads minutes only' { Get-LimitResetTime 'try again in 45 minutes' -Now $now | Should -Be ([datetime]'2026-11-27T10:45:00') }
    It 'returns null without a time' { Get-LimitResetTime 'usage limit reached' -Now $now | Should -BeNullOrEmpty }

    It 'forgets a reset time once it has passed' {
        $q = New-TestQueue
        Set-QueueLimit -QueueDir $q -Reset (Get-Date).AddHours(1)
        Get-QueueLimit $q | Should -Not -BeNullOrEmpty
        Set-QueueLimit -QueueDir $q -Reset (Get-Date).AddMinutes(-1)
        Get-QueueLimit $q | Should -BeNullOrEmpty
        Test-Path (Join-Path $q '.limit.json') | Should -BeFalse
    }
}

Describe 'Usage' {
    It 'parses claude json output' {
        $raw = '{"type":"result","is_error":false,"duration_ms":5400,"num_turns":2,"result":"hello","total_cost_usd":0.1345,"usage":{"input_tokens":10,"cache_read_input_tokens":100,"cache_creation_input_tokens":5,"output_tokens":30}}'
        $u = ConvertFrom-RunJson $raw
        $u.Result | Should -Be 'hello'
        $u.Cost | Should -Be 0.1345
        $u.Seconds | Should -Be 5
        $u.Turns | Should -Be 2
        $u.TokensIn | Should -Be 115
        $u.TokensOut | Should -Be 30
    }

    It 'returns null for plain text' { ConvertFrom-RunJson 'usage limit reached' | Should -BeNullOrEmpty }

    It 'sums usage across runs' {
        $job = @{ Meta = [ordered]@{} }
        $u = @{ Cost = 0.1; Seconds = 10; Turns = 2; TokensIn = 100; TokensOut = 5 }
        Add-JobUsage -Job $job -Usage $u
        Add-JobUsage -Job $job -Usage $u
        $job.Meta['cost'] | Should -Be '0.2000'
        $job.Meta['duration'] | Should -Be 20
        $job.Meta['turns'] | Should -Be 4
        $job.Meta['tokens_in'] | Should -Be 200
    }

    It 'formats durations' {
        Format-Duration 42 | Should -Be '42s'
        Format-Duration 125 | Should -Be '2m 5s'
        Format-Duration 3725 | Should -Be '1h 2m'
    }
}

Describe 'Invoke-StaleReaper' {
    It 'requeues a runner job whose process is gone' {
        $q = New-TestQueue
        $job = New-Job -QueueDir $q -Repo none -Path 'C:\w' -Permissions allow-all -Prompt 'p'
        [void](Set-JobStatus -Job $job -Status 'running' -Fields @{ worker = "runner:$($env:COMPUTERNAME):999999"; pid = 999999; attempts = 1 })
        $out = Invoke-StaleReaper -QueueDir $q -MaxAttempts 3
        $out | Should -Match 'requeued \(process gone\)'
        (Find-Job $q $job.Id).Meta['status'] | Should -Be 'pending'
    }

    It 'fails a job that went stale on its last attempt' {
        $q = New-TestQueue
        $job = New-Job -QueueDir $q -Repo none -Path 'C:\w' -Permissions allow-all -Prompt 'p'
        [void](Set-JobStatus -Job $job -Status 'running' -Fields @{ worker = 'session:x'; attempts = 3 })
        (Get-Item $job.Path).LastWriteTime = (Get-Date).AddHours(-5)
        [void](Invoke-StaleReaper -QueueDir $q -MaxAttempts 3 -StaleHours 4)
        $after = Find-Job $q $job.Id
        $after.Meta['status'] | Should -Be 'failed'
        (Split-JobBody $after.Body)['Result'] | Should -Match 'Gave up after 3 attempts'
    }

    It 'leaves a live runner job alone' {
        $q = New-TestQueue
        $job = New-Job -QueueDir $q -Repo none -Path 'C:\w' -Permissions allow-all -Prompt 'p'
        [void](Set-JobStatus -Job $job -Status 'running' -Fields @{ worker = "runner:$($env:COMPUTERNAME):$PID"; pid = $PID; attempts = 1 })
        Invoke-StaleReaper -QueueDir $q | Should -BeNullOrEmpty
        (Find-Job $q $job.Id).Meta['status'] | Should -Be 'running'
    }

    It 'leaves a recently active session job alone' {
        $q = New-TestQueue
        $job = New-Job -QueueDir $q -Repo none -Path 'C:\w' -Permissions allow-all -Prompt 'p'
        [void](Set-JobStatus -Job $job -Status 'running' -Fields @{ worker = 'session:x'; attempts = 1 })
        Invoke-StaleReaper -QueueDir $q | Should -BeNullOrEmpty
    }
}

Describe 'Read-LaterSettings' {
    It 'returns defaults for a missing file' {
        $s = (Read-LaterSettings -Path (Join-Path $TestDrive 'missing.json')).Settings
        $s.workspace | Should -Be 'C:\workspace'
        $s.maxAttempts | Should -Be 3
        $s.staleHours | Should -Be 4
        $s.command | Should -Be 'claude -p'
    }

    It 'reads values, expands env vars, warns on unknown keys' {
        $p = Join-Path $TestDrive 's.json'
        '{ "_comment": "x", "workspace": "%TEMP%", "exclude": ["a*"], "recentCount": 5, "showNone": false, "maxAttempts": 2, "bogus": 1 }' | Set-Content $p
        $r = Read-LaterSettings -Path $p
        $r.Settings.workspace | Should -Be $env:TEMP
        $r.Settings.recentCount | Should -Be 5
        $r.Settings.showNone | Should -BeFalse
        $r.Settings.maxAttempts | Should -Be 2
        $r.Warnings.Count | Should -Be 1
    }

    It 'rejects bad values' -ForEach @(
        @{ Json = '{ "defaultPermissions": "root" }' }
        @{ Json = '{ "recentCount": -1 }' }
        @{ Json = '{ "maxAttempts": 0 }' }
        @{ Json = '{ "requireGit": "yes" }' }
    ) {
        $p = Join-Path $TestDrive 'bad.json'
        $Json | Set-Content $p
        { Read-LaterSettings -Path $p } | Should -Throw
    }

    It 'requires defaultRepo when skipRepo is on' {
        $p = Join-Path $TestDrive 'skip.json'
        '{ "skipRepo": true }' | Set-Content $p
        { Read-LaterSettings -Path $p } | Should -Throw "*'defaultRepo' needs a value*"
    }

    It 'accepts skip flags with defaults' {
        $p = Join-Path $TestDrive 'skip-ok.json'
        '{ "defaultRepo": "none", "skipRepo": true, "defaultPermissions": "ask", "skipPermissions": true }' | Set-Content $p
        $s = (Read-LaterSettings -Path $p).Settings
        $s.skipRepo | Should -BeTrue
        $s.defaultRepo | Should -Be 'none'
        $s.skipPermissions | Should -BeTrue
        $s.defaultPermissions | Should -Be 'ask'
    }

    It 'rejects a non-text defaultRepo' {
        $p = Join-Path $TestDrive 'bad-repo.json'
        '{ "defaultRepo": 5 }' | Set-Content $p
        { Read-LaterSettings -Path $p } | Should -Throw
    }

    It 'accepts the example file without warnings' {
        $r = Read-LaterSettings -Path (Join-Path $PSScriptRoot '..' 'later.settings.example.json')
        $r.Warnings.Count | Should -Be 0
    }
}

Describe 'Run command' {
    It 'splits words and keeps quoted parts whole' {
        (Split-CommandLine 'my-agent --model "big one" -x') -join '|' | Should -Be 'my-agent|--model|big one|-x'
    }
    It 'knows claude from anything else' {
        $c = Resolve-RunCommand 'claude -p'
        $c.Exe | Should -Be 'claude'; $c.IsClaude | Should -BeTrue; $c.Args -join ' ' | Should -Be '-p'
        (Resolve-RunCommand 'C:\tools\claude.cmd -p').IsClaude | Should -BeTrue
        $o = Resolve-RunCommand 'copilot -p --allow-all-tools'
        $o.IsClaude | Should -BeFalse; $o.Args.Count | Should -Be 2
    }
    It 'reads command from settings and rejects an empty one' {
        $p = Join-Path $TestDrive 'cmd.json'
        '{ "command": "copilot -p" }' | Set-Content $p
        (Read-LaterSettings -Path $p).Settings.command | Should -Be 'copilot -p'
        '{ "command": "  " }' | Set-Content $p
        { Read-LaterSettings -Path $p } | Should -Throw "*'command'*"
    }
}
