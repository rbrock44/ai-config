<#
Works the prompt queue headlessly when nothing else is.

The Stop hook (claude\hooks\prompt-queue.js) only fires when an open session ends a turn, so a
queue filled while out of tokens sits there until someone happens to be in a session. This
script closes that gap: run it on a schedule (see -Install) and it works waiting jobs one at a
time, each in its own `claude -p` run.

Per job it records the worker, a fresh Claude session id (so `later resume <id>` opens the whole
conversation), the process id, timestamps, and writes the run's output to logs/<id>.log. If
tokens are still out, the job goes back to pending and the next scheduled run tries again.

Headless sessions cannot ask, so `ask` jobs are left in pending for an interactive session.
Runner activity (not job output) goes to <queue>\runner.log.

  .\run-queue.ps1             # run once now
  .\run-queue.ps1 -Install    # schedule every 30 minutes (current user, only while logged on)
  .\run-queue.ps1 -Uninstall  # remove the schedule
#>
param(
    [string]$Workspace = 'C:\workspace',
    [int]$EveryMinutes = 30,
    [string]$PermissionMode = 'auto',
    [switch]$Install,
    [switch]$Uninstall
)

$ErrorActionPreference = 'Stop'
$TaskName = 'prompt-queue-runner'
. (Join-Path $PSScriptRoot 'queue-jobs.ps1')

if ($Uninstall) {
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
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
        -Description 'Works C:\workspace\.prompt-queue with claude -p when prompts are waiting' -Force | Out-Null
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
$LimitText  = '(usage|rate|session|weekly)[ -]limit|limit (reached|exceeded)|out of (tokens|credits)|resets? (at|in)'

function Write-RunnerLog([string]$Message) {
    Add-Content -Path $RunnerLog -Value ('{0}  {1}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $Message)
}

function Test-Workable {
    @(Get-ChildItem $PendingDir -Filter '*.md' -ErrorAction SilentlyContinue |
        Where-Object { (Read-Job $_.FullName).Meta['permissions'] -ne 'ask' }).Count -gt 0
}

# Runs one claimed job to completion. Returns 'done', 'failed', or 'deferred' (out of tokens).
function Invoke-Job {
    param([hashtable]$Job)

    $session = [guid]::NewGuid().ToString()
    $log     = Join-Path (Join-Path $QueueDir 'logs') "$($Job.Id).log"
    $prompt  = Join-Path (Join-Path $QueueDir 'logs') "$($Job.Id).prompt.txt"
    $errLog  = "$log.err"
    $workDir = if ($Job.Meta['path'] -and (Test-Path -LiteralPath $Job.Meta['path'])) { $Job.Meta['path'] } else { $Workspace }

    $task = (Split-JobBody $Job.Body)['Prompt']
    $permissionNote = switch ($Job.Meta['permissions']) {
        'read-only' { 'Permissions: read-only. Investigate and report only; change nothing.' }
        default     { 'Permissions: allow-all. Act without asking.' }
    }
    $instructions = @"
You are working one queued job headlessly from a scheduler; nobody can answer questions.
Work in $workDir and follow that repo's own instructions file. $permissionNote
Never commit or push - commits wait for the user's approval. Do not edit or move the queue file;
the runner records the result.
If you need an answer or approval to continue, do what you can, then explain what is needed.
End your final message with a short summary of what you did (files touched, tests run, suggested
lowercase one-line commit message if anything changed), then a last line that is exactly
QUEUE-STATUS: done   or   QUEUE-STATUS: failed

The job:

$task
"@
    [IO.File]::WriteAllText($prompt, $instructions, [Text.UTF8Encoding]::new($false))

    $claude = (Get-Command claude.cmd).Source
    $claudeArgs = @('-p', '--session-id', $session, '--permission-mode', $PermissionMode, '--name', "queue-$($Job.Id)")
    $proc = Start-Process -FilePath $claude -ArgumentList $claudeArgs -WorkingDirectory $workDir -NoNewWindow -PassThru `
        -RedirectStandardInput $prompt -RedirectStandardOutput $log -RedirectStandardError $errLog

    $Job = Set-JobStatus -Job $Job -Status 'running' -Event "started by $Worker, session $session" -Fields @{
        session = $session; pid = $proc.Id; started = (Get-JobTimestamp); log = $log }

    $proc.WaitForExit()
    $code = $proc.ExitCode

    # Fold stderr into the log so `later log` shows everything.
    if ((Test-Path $errLog) -and (Get-Item $errLog).Length -gt 0) {
        Add-Content -Path $log -Value "`n--- stderr ---`n$(Get-Content $errLog -Raw)"
    }
    Remove-Item $errLog, $prompt -Force -ErrorAction SilentlyContinue
    $output = if (Test-Path $log) { Get-Content $log -Raw } else { '' }
    $output = "$output"

    # The job may have been cancelled while it ran.
    $current = Find-Job $QueueDir $Job.Id
    if ($current.Meta['status'] -eq 'cancelled') { return 'cancelled' }

    $marker = [regex]::Match($output, '(?m)^\s*QUEUE-STATUS:\s*(done|failed)\s*$')
    if (-not $marker.Success -and $output -match $LimitText) {
        [void](Set-JobStatus -Job $current -Status 'pending' -Event "deferred: out of tokens (exit $code), will retry" -Fields @{
            worker = ''; pid = ''; started = ''; picked_up = '' })
        return 'deferred'
    }

    $status = if ($marker.Success) { $marker.Groups[1].Value } elseif ($code -eq 0) { 'done' } else { 'failed' }
    $summary = ($output -replace '(?m)^\s*QUEUE-STATUS:.*$', '').Trim()
    if (-not $summary) { $summary = "(no output, exit $code)" }
    if ($summary.Length -gt 4000) { $summary = $summary.Substring($summary.Length - 4000) + "`n`n(trimmed - full output: later log $($Job.Id))" }
    Set-JobResult -Job $current -Text $summary
    [void](Set-JobStatus -Job $current -Status $status -Event "$status (exit $code)" -Fields @{ finished = (Get-JobTimestamp); pid = '' })
    $status
}

if (-not (Test-Path $PendingDir)) { return }
Initialize-QueueDir $QueueDir
if (-not (Test-Workable)) { return }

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
Set-Content -Path $RunLock -Value $PID

try {
    Write-RunnerLog "start: $Worker, permission mode $PermissionMode"
    while ($job = Invoke-JobClaim -QueueDir $QueueDir -Worker $Worker -SkipAsk) {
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
        if ($outcome -eq 'deferred') { Write-RunnerLog 'out of tokens - stopping until the next run'; break }
    }
    Write-RunnerLog "end: $(@(Get-ChildItem $PendingDir -Filter '*.md').Count) still pending"
}
finally {
    Remove-Item $RunLock -Force -ErrorAction SilentlyContinue
}
