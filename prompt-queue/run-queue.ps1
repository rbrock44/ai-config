<#
Works the prompt queue headlessly when nothing else is.

The Stop hook (claude\hooks\prompt-queue.js) only fires when an open session ends a turn, so a
queue filled while out of tokens sits there until someone happens to be in a session. This
script closes that gap: run it on a schedule (see -Install) and it works waiting jobs one at a
time, each in its own run of the agent named by the 'command' setting (default `claude -p`).

Per job it records the worker, a fresh Claude session id (so `later resume <id>` opens the whole
conversation), the process id, timestamps, and writes the run's output to logs/<id>.log. If
tokens are still out, the job goes back to pending and the next scheduled run tries again.

A job that needs an answer (any `ask` job before it changes anything, or any job that hits a
question) stops as needs-input; `later answer <id> "..."` resumes the same session next run.
Runner activity (not job output) goes to <queue>\runner.log.

  .\run-queue.ps1             # run once now
  .\run-queue.ps1 -Install    # schedule every 30 minutes (current user, only while logged on)
  .\run-queue.ps1 -Uninstall  # remove the schedule
#>
param(
    [string]$Workspace = 'C:\workspace',
    [int]$EveryMinutes = 30,
    [string]$PermissionMode = 'auto',
    [string]$Settings = (Join-Path $PSScriptRoot 'later.settings.json'),
    [switch]$Install,
    [switch]$Uninstall
)

$ErrorActionPreference = 'Stop'
$TaskName = 'prompt-queue-runner'
. (Join-Path $PSScriptRoot 'queue-jobs.ps1')

if ($Uninstall) {
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
    if (Get-ScheduledTask -TaskName "$TaskName-reset" -ErrorAction SilentlyContinue) {
        Unregister-ScheduledTask -TaskName "$TaskName-reset" -Confirm:$false
    }
    Write-Host "Removed scheduled task $TaskName"
    return
}

if ($Install) {
    $pwsh   = (Get-Command pwsh).Source
    $action = New-ScheduledTaskAction -Execute $pwsh `
        -Argument "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$PSCommandPath`" -Workspace `"$Workspace`" -PermissionMode $PermissionMode"
    $trigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) `
        -RepetitionInterval (New-TimeSpan -Minutes $EveryMinutes)
    $settings = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -StartWhenAvailable `
        -ExecutionTimeLimit (New-TimeSpan -Hours 4) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
    Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Settings $settings `
        -Description 'Works C:\workspace\.prompt-queue with the later agent command when prompts are waiting' -Force | Out-Null
    Write-Host "Scheduled $TaskName every $EveryMinutes minutes"
    return
}

$QueueDir   = Join-Path $Workspace '.prompt-queue'
$PendingDir = Join-Path $QueueDir 'pending'
$WorkingDir = Join-Path $QueueDir 'working'
$RunnerLog  = Join-Path $QueueDir 'runner.log'
$RunLock    = Join-Path $QueueDir '.runner.lock'
$HookLock   = Join-Path $QueueDir '.worker.json'
$StaleAfter = New-TimeSpan -Minutes 30
$Worker     = "runner:$($env:COMPUTERNAME):$PID"
$ResetTask  = "$TaskName-reset"
$script:LastOutput = ''

function Write-RunnerLog([string]$Message) {
    Add-Content -Path $RunnerLog -Value ('{0}  {1}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $Message)
}

function Test-Workable {
    @(Get-ChildItem $PendingDir -Filter '*.md' -ErrorAction SilentlyContinue).Count -gt 0
}

# Runs one claimed job to completion. Returns 'done', 'failed', or 'deferred' (out of tokens).
function Invoke-Job {
    param([hashtable]$Job)

    # Only claude can pick a session back up; other agents get the job again with the answer added.
    $answered = $Job.Meta['answer_pending'] -eq 'true'
    $resume   = $answered -and $Run.IsClaude -and $Job.Meta['session']
    $session = if ($resume) { $Job.Meta['session'] } else { [guid]::NewGuid().ToString() }
    $log     = Join-Path (Join-Path $QueueDir 'logs') "$($Job.Id).log"
    $prompt  = Join-Path (Join-Path $QueueDir 'logs') "$($Job.Id).prompt.txt"
    $errLog  = "$log.err"
    $workDir = if ($Job.Meta['path'] -and (Test-Path -LiteralPath $Job.Meta['path'])) { $Job.Meta['path'] } else { $Workspace }

    $finishRules = @"
End your final message with a short summary of what you did (files touched, tests run, suggested
lowercase one-line commit message if anything changed), then a last line that is exactly one of
QUEUE-STATUS: done
QUEUE-STATUS: failed
QUEUE-STATUS: needs-input
Use needs-input when you need an answer or approval to go on: put the question, and exactly what
you would do for each likely answer, in the summary. The user answers and this session resumes.
"@

    if ($resume) {
        $instructions = @"
The user answered your question on this queued job:

$(Get-JobLastAnswer $Job)

Continue the job with that answer. Same rules as before: never commit or push, do not edit or
move the queue file.
$finishRules
"@
    } else {
        $task = (Split-JobBody $Job.Body)['Prompt']
        $permissionNote = switch ($Job.Meta['permissions']) {
            'read-only' { 'Permissions: read-only. Investigate and report only; change nothing.' }
            'ask'       { 'Permissions: ask. Investigate freely, but before any edit, any command that changes something, or anything outward-facing, stop and ask with needs-input - say exactly what you plan to do.' }
            default     { 'Permissions: allow-all. Act without asking.' }
        }
        $instructions = @"
You are working one queued job headlessly from a scheduler; nobody can answer mid-run.
Work in $workDir and follow that repo's own instructions file. $permissionNote
Never commit or push - commits wait for the user's approval. Do not edit or move the queue file;
the runner records the result.
$finishRules

The job:

$task
"@
        if ($answered) {
            $instructions += @"


You worked this job before and stopped with a question. Your earlier result:

$((Split-JobBody $Job.Body)['Result'])

The user's answer:

$(Get-JobLastAnswer $Job)

Continue from there.
"@
        }
    }
    [IO.File]::WriteAllText($prompt, $instructions, [Text.UTF8Encoding]::new($false))

    if ($resume -and (Test-Path $log)) { Add-Content -Path $log -Value "`n--- resumed $(Get-JobTimestamp) ---`n" }
    $runLog = "$log.run"
    $runArgs = @($Run.Args)
    if ($Run.IsClaude) {
        if ('-p' -notin $runArgs -and '--print' -notin $runArgs) { $runArgs = @('-p') + $runArgs }
        $runArgs += if ($resume) { @('--resume', $session) } else { @('--session-id', $session, '--name', "queue-$($Job.Id)") }
        $runArgs += @('--permission-mode', $PermissionMode, '--output-format', 'json')
    } else {
        $session = ''
    }
    $proc = Start-Process -FilePath $Run.Path -ArgumentList $runArgs -WorkingDirectory $workDir -NoNewWindow -PassThru `
        -RedirectStandardInput $prompt -RedirectStandardOutput $runLog -RedirectStandardError $errLog

    $sessionNote = if ($session) { ", session $session" } else { '' }
    $Job = Set-JobStatus -Job $Job -Status 'running' -Event "$($resume ? 'resumed' : 'started') by $Worker ($($Run.Exe))$sessionNote" -Fields @{
        session = $session; pid = $proc.Id; started = (Get-JobTimestamp); log = $log; answer_pending = '' }

    $proc.WaitForExit()
    $code = $proc.ExitCode

    # stdout is one JSON result (text, cost, timing, tokens). Keep the raw JSON next to the log,
    # add the numbers to the job, and use the result text as this run's output.
    $raw = if (Test-Path $runLog) { "$(Get-Content $runLog -Raw)" } else { '' }
    $usage = ConvertFrom-RunJson $raw
    if ($usage) {
        Set-Content -Path ([IO.Path]::ChangeExtension($log, '.json')) -Value $raw.Trim() -Encoding utf8
        $Job = Find-Job $QueueDir $Job.Id
        Add-JobUsage -Job $Job -Usage $usage
        Save-Job $Job
    }
    # This run's output, plus stderr, appended to the job's log so `later log` shows every run.
    $output = if ($usage) { [string]$usage.Result } else { $raw }
    if ((Test-Path $errLog) -and (Get-Item $errLog).Length -gt 0) { $output += "`n--- stderr ---`n$(Get-Content $errLog -Raw)" }
    Add-Content -Path $log -Value $output
    Remove-Item $errLog, $prompt, $runLog -Force -ErrorAction SilentlyContinue
    $script:LastOutput = $output

    # The job may have been cancelled while it ran.
    $current = Find-Job $QueueDir $Job.Id
    if ($current.Meta['status'] -eq 'cancelled') { return 'cancelled' }

    $marker = [regex]::Match($output, '(?m)^\s*QUEUE-STATUS:\s*(done|failed|needs-input)\s*$')
    if (-not $marker.Success -and (Test-LimitText $output)) {
        # Running out of tokens is not the job's fault - give the attempt back.
        $attempts = [Math]::Max(0, [int]($current.Meta['attempts'] ?? 1) - 1)
        [void](Set-JobStatus -Job $current -Status 'pending' -Event "deferred: out of tokens (exit $code), will retry" -Fields @{
            worker = ''; pid = ''; started = ''; picked_up = ''; attempts = $attempts })
        return 'deferred'
    }

    $status = if ($marker.Success) { $marker.Groups[1].Value } elseif ($code -eq 0) { 'done' } else { 'failed' }
    $summary = ($output -replace '(?m)^\s*QUEUE-STATUS:.*$', '').Trim()
    if (-not $summary) { $summary = "(no output, exit $code)" }
    if ($summary.Length -gt 4000) { $summary = $summary.Substring($summary.Length - 4000) + "`n`n(trimmed - full output: later log $($Job.Id))" }
    Set-JobResult -Job $current -Text $summary
    $eventText = if ($status -eq 'needs-input') { "needs-input (exit $code) - answer with: later answer $($Job.Id) `"...`"" } else { "$status (exit $code)" }
    $finished = if ($status -eq 'needs-input') { '' } else { Get-JobTimestamp }
    [void](Set-JobStatus -Job $current -Status $status -Event $eventText -Fields @{ finished = $finished; pid = '' })
    $status
}

# Schedules one extra run just after tokens come back, so the queue doesn't wait for the next poll.
function Register-ResetRun {
    param([datetime]$At)
    $pwsh   = (Get-Command pwsh).Source
    $action = New-ScheduledTaskAction -Execute $pwsh `
        -Argument "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$PSCommandPath`" -Workspace `"$Workspace`" -PermissionMode $PermissionMode"
    $trigger  = New-ScheduledTaskTrigger -Once -At $At
    $settings = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -StartWhenAvailable `
        -ExecutionTimeLimit (New-TimeSpan -Hours 4) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
    Register-ScheduledTask -TaskName $ResetTask -Action $action -Trigger $trigger -Settings $settings `
        -Description 'One run of the prompt-queue runner right after Claude tokens reset' -Force | Out-Null
}

if (-not (Test-Path $PendingDir)) { return }
Initialize-QueueDir $QueueDir

# Abandoned jobs (process gone, or untouched for staleHours) go back to pending, or fail once
# they have used maxAttempts.
$config = (Read-LaterSettings -Path $Settings).Settings
$Run = Resolve-RunCommand $config.command
foreach ($line in Invoke-StaleReaper -QueueDir $QueueDir -MaxAttempts $config.maxAttempts -StaleHours $config.staleHours) {
    Write-RunnerLog "reaper: $line"
}

if (-not (Test-Workable)) { return }

# Known to be out of tokens? Don't spend a claude start finding that out again.
$limit = Get-QueueLimit $QueueDir
if ($limit) { Write-RunnerLog "skip: out of tokens until $($limit.ToString('yyyy-MM-dd HH:mm'))"; return }

# Another worker on it? The hook's lock, or anything in working/ touched recently.
$now = Get-Date
if (Test-Path $HookLock) {
    try {
        $lock = Get-Content $HookLock -Raw | ConvertFrom-Json
        $updated = [DateTimeOffset]::FromUnixTimeMilliseconds([long]$lock.updated).LocalDateTime
        if ($now - $updated -lt $StaleAfter) { Write-RunnerLog 'skip: interactive session holds the queue'; return }
    } catch { }
}
$busy = Get-ChildItem $WorkingDir -Filter '*.md' -ErrorAction SilentlyContinue |
    Where-Object { $now - $_.LastWriteTime -lt $StaleAfter }
if ($busy) { Write-RunnerLog "skip: $(@($busy).Count) job(s) in working/ touched in the last 30 min"; return }

# One runner at a time, even if the scheduler overlaps.
if ((Test-Path $RunLock) -and ($now - (Get-Item $RunLock).LastWriteTime -lt (New-TimeSpan -Hours 4))) {
    Write-RunnerLog 'skip: runner already active'; return
}
# The agent has to be installed. Application finds claude.cmd / .exe, never a .ps1 shim.
$found = Get-Command $Run.Exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
if (-not $found) { Write-RunnerLog "skip: command '$($Run.Exe)' not found (setting 'command' is '$($config.command)')"; return }
$Run.Path = $found.Source
Set-Content -Path $RunLock -Value $PID

try {
    Write-RunnerLog "start: $Worker, command '$($config.command)', permission mode $PermissionMode"
    while ($job = Invoke-JobClaim -QueueDir $QueueDir -Worker $Worker) {
        Write-RunnerLog "job $($job.Id): picked up"
        try { $outcome = Invoke-Job $job }
        catch {
            $outcome = 'failed'
            try {
                $j = Find-Job $QueueDir $job.Id
                Set-JobResult -Job $j -Text "Runner error: $($_.Exception.Message)"
                [void](Set-JobStatus -Job $j -Status 'failed' -Event 'failed: runner error' -Fields @{ finished = (Get-JobTimestamp); pid = '' })
            } catch { }
        }
        Write-RunnerLog "job $($job.Id): $outcome"
        Set-Content -Path $RunLock -Value $PID   # heartbeat
        if ($outcome -eq 'deferred') {
            $reset = Get-LimitResetTime $script:LastOutput
            if ($reset) {
                Set-QueueLimit -QueueDir $QueueDir -Reset $reset
                try {
                    Register-ResetRun -At $reset.AddMinutes(2)
                    Write-RunnerLog "out of tokens until $($reset.ToString('yyyy-MM-dd HH:mm')) - extra run scheduled for 2 min after"
                } catch {
                    Write-RunnerLog "out of tokens until $($reset.ToString('yyyy-MM-dd HH:mm')) - could not schedule extra run: $($_.Exception.Message)"
                }
            } else {
                Write-RunnerLog 'out of tokens, reset time not found in the message - next scheduled run retries'
            }
            break
        }
    }
    Write-RunnerLog "end: $(@(Get-ChildItem $PendingDir -Filter '*.md').Count) still pending"
}
finally {
    Remove-Item $RunLock -Force -ErrorAction SilentlyContinue
}
