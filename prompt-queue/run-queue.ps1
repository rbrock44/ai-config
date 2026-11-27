<#
Works the prompt queue headlessly when nothing else is.

The Stop hook (claude\hooks\prompt-queue.js) only fires when an open session ends a turn, so a
queue filled while out of tokens sits there until someone happens to be in a session. This
script closes that gap: run it on a schedule (see -Install) and it starts `claude -p` to work
the queue whenever prompts are waiting and no other worker is on them.

If tokens are still out, claude exits with a limit error, the files stay in pending, and the
next scheduled run tries again. Output goes to <queue>\runner.log.

Headless sessions cannot ask, so `ask` prompts are left in pending for an interactive session.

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
$Log        = Join-Path $QueueDir 'runner.log'
$RunLock    = Join-Path $QueueDir '.runner.lock'
$HookLock   = Join-Path $QueueDir '.worker.json'
$StaleAfter = New-TimeSpan -Minutes 30

function Write-Log([string]$Message) {
    Add-Content -Path $Log -Value ('{0}  {1}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $Message)
}

function Get-Permission([string]$File) {
    $m = Select-String -Path $File -Pattern '^permissions:\s*(\S+)' | Select-Object -First 1
    if ($m) { $m.Matches[0].Groups[1].Value } else { 'ask' }
}

if (-not (Test-Path $PendingDir)) { return }

# Only prompts a headless session can actually do. `ask` waits for an interactive session.
$workable = @(Get-ChildItem $PendingDir -Filter '*.md' | Where-Object { (Get-Permission $_.FullName) -ne 'ask' })
if ($workable.Count -eq 0) { return }

# Another worker on it? The hook's lock, or anything in working/ touched recently.
$now = Get-Date
if (Test-Path $HookLock) {
    try {
        $lock = Get-Content $HookLock -Raw | ConvertFrom-Json
        $updated = [DateTimeOffset]::FromUnixTimeMilliseconds([long]$lock.updated).LocalDateTime
        if ($now - $updated -lt $StaleAfter) { Write-Log "skip: interactive session holds the queue"; return }
    } catch { }
}
$busy = Get-ChildItem $WorkingDir -Filter '*.md' -ErrorAction SilentlyContinue |
    Where-Object { $now - $_.LastWriteTime -lt $StaleAfter }
if ($busy) { Write-Log "skip: $(@($busy).Count) prompt(s) in working/ touched in the last 30 min"; return }

# One runner at a time, even if the scheduler overlaps.
if (Test-Path $RunLock) {
    if ($now - (Get-Item $RunLock).LastWriteTime -lt (New-TimeSpan -Hours 4)) { Write-Log 'skip: runner already active'; return }
}
Set-Content -Path $RunLock -Value $PID

try {
    Write-Log "start: $($workable.Count) workable prompt(s), permission mode $PermissionMode"
    $prompt = @"
You are running headless from a scheduler; nobody can answer questions. Read $QueueDir\README.md
and work the queue. Only take prompts whose permissions are allow-all or read-only; leave every
`ask` prompt untouched in pending/. If a prompt needs an answer or approval to continue, finish what
you can, record what is needed in its ## Result, and move it to failed/. Never commit or push.
"@
    Push-Location $Workspace
    try {
        $output = & claude -p $prompt --permission-mode $PermissionMode 2>&1 | Out-String
        $code = $LASTEXITCODE
    } finally { Pop-Location }
    Add-Content -Path $Log -Value $output.TrimEnd()
    Write-Log "end: exit $code, $(@(Get-ChildItem $PendingDir -Filter '*.md').Count) still pending"
}
finally {
    Remove-Item $RunLock -Force -ErrorAction SilentlyContinue
}
