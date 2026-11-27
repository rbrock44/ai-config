<#
Shared job helpers for the prompt queue. Dot-source it: `. "$PSScriptRoot\queue-jobs.ps1"`.

A job is one markdown file. The folder it sits in is the coarse state, and moving the file is
the claim - a move only succeeds once, so two workers can never take the same job.

  pending/    status: pending
  working/    status: picked-up (claimed) or running (agent started)
  waiting/    status: needs-input (stopped on a question - `later answer` resumes it)
  done/       status: done
  failed/     status: failed
  cancelled/  status: cancelled

Frontmatter holds who has it and when; a `## History` section records every change; agents add
`## Result`. Headless runs write their output to logs/<id>.log.
#>

$JobStatusFolder = [ordered]@{
    'pending'   = 'pending'
    'picked-up' = 'working'
    'running'     = 'working'
    'needs-input' = 'waiting'
    'done'        = 'done'
    'failed'      = 'failed'
    'cancelled'   = 'cancelled'
}
$JobFolders = @('pending', 'working', 'waiting', 'done', 'failed', 'cancelled')
$JobFields  = @('id', 'created', 'repo', 'path', 'permissions', 'status', 'worker', 'session', 'pid',
                'attempts', 'answer_pending', 'picked_up', 'started', 'finished', 'log',
                'cost', 'duration', 'turns', 'tokens_in', 'tokens_out')

function Get-JobTimestamp { (Get-Date).ToString('yyyy-MM-ddTHH:mm:ss') }

function Initialize-QueueDir {
    param([Parameter(Mandatory)][string]$QueueDir)
    foreach ($dir in @($QueueDir) + ($JobFolders + 'logs' | ForEach-Object { Join-Path $QueueDir $_ })) {
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir | Out-Null }
    }
}

# Parses one job file. Returns @{ Path; Folder; Id; Meta (ordered); Body }.
function Read-Job {
    param([Parameter(Mandatory)][string]$Path)
    $text = (Get-Content -LiteralPath $Path -Raw -Encoding utf8) -replace "`r`n", "`n"
    $meta = [ordered]@{}
    $body = $text
    if ($text -match '(?s)^---\n(.*?)\n---\n?(.*)$') {
        $front = $Matches[1]
        $body  = $Matches[2]   # grab before the line matches below overwrite $Matches
        foreach ($line in $front -split "`n") {
            if ($line -match '^([A-Za-z_]+):\s*(.*)$') { $meta[$Matches[1]] = $Matches[2].Trim() }
        }
    }
    $id = [IO.Path]::GetFileNameWithoutExtension($Path)
    if (-not $meta['id']) { $meta['id'] = $id }
    @{
        Path   = $Path
        Folder = Split-Path (Split-Path $Path -Parent) -Leaf
        Id     = $id
        Meta   = $meta
        Body   = $body.TrimStart("`n")
    }
}

function Save-Job {
    param([Parameter(Mandatory)][hashtable]$Job)
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add('---')
    $keys = @($JobFields | Where-Object { $Job.Meta.Contains($_) }) + @($Job.Meta.Keys | Where-Object { $_ -notin $JobFields })
    foreach ($key in $keys) { $lines.Add("${key}: $($Job.Meta[$key])") }
    $lines.Add('---')
    $lines.Add('')
    $content = ($lines -join "`n") + "`n" + $Job.Body.TrimEnd() + "`n"
    [IO.File]::WriteAllText($Job.Path, $content, [Text.UTF8Encoding]::new($false))
}

# Splits the body into the prompt and named `## ` sections (History, Result, ...).
function Split-JobBody {
    param([string]$Body)
    $parts = [regex]::Split($Body, '(?m)^(?=## )')
    $result = [ordered]@{ Prompt = $parts[0].Trim() }
    foreach ($part in $parts | Select-Object -Skip 1) {
        if ($part -match '(?s)^## (.+?)\n(.*)$') { $result[$Matches[1].Trim()] = $Matches[2].Trim() }
        else { $result[($part -replace '^##\s*', '').Trim()] = '' }
    }
    $result
}

function Join-JobBody {
    param([System.Collections.Specialized.OrderedDictionary]$Sections)
    $out = [System.Collections.Generic.List[string]]::new()
    $out.Add($Sections['Prompt'])
    foreach ($key in $Sections.Keys | Where-Object { $_ -ne 'Prompt' }) {
        $out.Add('')
        $out.Add("## $key")
        $out.Add('')
        if ($Sections[$key]) { $out.Add($Sections[$key]) }
    }
    ($out -join "`n").TrimEnd() + "`n"
}

function Add-JobEvent {
    param([Parameter(Mandatory)][hashtable]$Job, [Parameter(Mandatory)][string]$Text)
    $sections = Split-JobBody $Job.Body
    $entry = "- $(Get-JobTimestamp)  $Text"
    $history = if ($sections.Contains('History') -and $sections['History']) { "$($sections['History'])`n$entry" } else { $entry }
    # History sits right after the prompt, before Result and anything else.
    $rebuilt = [ordered]@{ Prompt = $sections['Prompt']; History = $history }
    foreach ($key in $sections.Keys | Where-Object { $_ -notin 'Prompt', 'History' }) { $rebuilt[$key] = $sections[$key] }
    $Job.Body = Join-JobBody $rebuilt
}

function Set-JobResult {
    param([Parameter(Mandatory)][hashtable]$Job, [Parameter(Mandatory)][string]$Text)
    $sections = Split-JobBody $Job.Body
    $sections['Result'] = $Text.Trim()
    $Job.Body = Join-JobBody $sections
}

# Records an answer to a needs-input job and sends it back to pending. The runner resumes the
# job's Claude session with the answer instead of starting fresh.
function Add-JobAnswer {
    param([Parameter(Mandatory)][hashtable]$Job, [Parameter(Mandatory)][string]$Text)
    if ($Job.Meta['status'] -ne 'needs-input') { throw "$($Job.Id) is $($Job.Meta['status']), not needs-input" }
    $sections = Split-JobBody $Job.Body
    $entry = "**$(Get-JobTimestamp)**`n`n$($Text.Trim())"
    $sections['Answers'] = if ($sections.Contains('Answers') -and $sections['Answers']) { "$($sections['Answers'])`n`n$entry" } else { $entry }
    $Job.Body = Join-JobBody $sections
    Set-JobStatus -Job $Job -Status 'pending' -Event 'answered, back to pending' -Fields @{
        answer_pending = 'true'; worker = ''; pid = ''; picked_up = ''; started = ''; finished = '' }
}

# The most recent answer text, or $null.
function Get-JobLastAnswer {
    param([Parameter(Mandatory)][hashtable]$Job)
    $answers = (Split-JobBody $Job.Body)['Answers']
    if (-not $answers) { return $null }
    $parts = [regex]::Split($answers, '(?m)^\*\*\d{4}-\d{2}-\d{2}T[\d:]+\*\*\s*$')
    ($parts | Where-Object { $_.Trim() } | Select-Object -Last 1).Trim()
}

function Get-Jobs {
    param([Parameter(Mandatory)][string]$QueueDir, [string[]]$Folders = $JobFolders)
    $jobs = foreach ($folder in $Folders) {
        $dir = Join-Path $QueueDir $folder
        if (Test-Path -LiteralPath $dir) {
            Get-ChildItem -LiteralPath $dir -Filter '*.md' | ForEach-Object { Read-Job $_.FullName }
        }
    }
    @($jobs | Sort-Object { $_.Id })
}

# Exact id, else a unique substring match. Throws when nothing or several match.
function Find-Job {
    param([Parameter(Mandatory)][string]$QueueDir, [Parameter(Mandatory)][string]$Id)
    $all = Get-Jobs $QueueDir
    $exact = @($all | Where-Object { $_.Id -eq $Id })
    if ($exact.Count -eq 1) { return $exact[0] }
    $hits = @($all | Where-Object { $_.Id -like "*$Id*" })
    if ($hits.Count -eq 1) { return $hits[0] }
    if ($hits.Count -eq 0) { throw "No job matches '$Id'. Try: later list" }
    throw "'$Id' matches $($hits.Count) jobs: $(($hits | ForEach-Object Id) -join ', ')"
}

# Moves the file to the folder for $Status, updates fields, logs the change, saves.
# The move happens first, so a failed claim changes nothing.
function Set-JobStatus {
    param(
        [Parameter(Mandatory)][hashtable]$Job,
        [Parameter(Mandatory)][ValidateScript({ $JobStatusFolder.Contains($_) })][string]$Status,
        [hashtable]$Fields = @{},
        [string]$Event
    )
    $folder = $JobStatusFolder[$Status]
    if ($Job.Folder -ne $folder) {
        $queueDir = Split-Path (Split-Path $Job.Path -Parent) -Parent
        $target = Join-Path (Join-Path $queueDir $folder) (Split-Path $Job.Path -Leaf)
        Move-Item -LiteralPath $Job.Path -Destination $target -ErrorAction Stop
        $Job.Path = $target
        $Job.Folder = $folder
    }
    $Job.Meta['status'] = $Status
    foreach ($key in $Fields.Keys) { $Job.Meta[$key] = $Fields[$key] }
    Add-JobEvent -Job $Job -Text ($Event ? $Event : $Status)
    Save-Job $Job
    $Job
}

# Claims the oldest pending job. Returns it (now picked-up, in working/) or $null.
function Invoke-JobClaim {
    param(
        [Parameter(Mandatory)][string]$QueueDir,
        [Parameter(Mandatory)][string]$Worker,
        [string]$Session = '',
        [switch]$SkipAsk
    )
    foreach ($job in Get-Jobs $QueueDir -Folders 'pending') {
        if ($SkipAsk -and $job.Meta['permissions'] -eq 'ask') { continue }
        $attempts = [int]($job.Meta['attempts'] ?? 0) + 1
        # An answered job keeps its session so the conversation continues where it stopped.
        $keepSession = $job.Meta['answer_pending'] -eq 'true' -and $job.Meta['session']
        $sessionValue = if ($keepSession) { $job.Meta['session'] } else { $Session }
        try {
            return Set-JobStatus -Job $job -Status 'picked-up' -Event "picked-up by $Worker (attempt $attempts)" -Fields @{
                worker = $Worker; session = $sessionValue; pid = ''; attempts = $attempts
                picked_up = (Get-JobTimestamp); started = ''; finished = ''
            }
        }
        catch { continue }   # another worker moved it first
    }
    $null
}

function New-Job {
    param(
        [Parameter(Mandatory)][string]$QueueDir,
        [Parameter(Mandatory)][string]$Repo,
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Permissions,
        [Parameter(Mandatory)][string]$Prompt
    )
    Initialize-QueueDir $QueueDir
    $now = Get-Date
    $id  = '{0}_{1}' -f $now.ToString('yyyy-MM-dd_HHmmss'), $Repo
    $job = @{
        Path   = Join-Path (Join-Path $QueueDir 'pending') "$id.md"
        Folder = 'pending'
        Id     = $id
        Meta   = [ordered]@{
            id = $id; created = $now.ToString('yyyy-MM-ddTHH:mm:ss'); repo = $Repo; path = $Path
            permissions = $Permissions; status = 'pending'; attempts = 0
        }
        Body   = $Prompt.Trim() + "`n"
    }
    Add-JobEvent -Job $job -Text 'queued'
    Save-Job $job
    $job
}

# --- usage ---------------------------------------------------------------------

# Parses `claude -p --output-format json` stdout. Returns @{ Result; Cost; Seconds; Turns;
# TokensIn; TokensOut; IsError } or $null when it isn't that JSON (e.g. a plain limit message).
function ConvertFrom-RunJson {
    param([string]$Raw)
    if (-not $Raw -or $Raw.TrimStart()[0] -ne '{') { return $null }
    try { $j = $Raw | ConvertFrom-Json } catch { return $null }
    if ($null -eq $j.PSObject.Properties['result'] -and $null -eq $j.PSObject.Properties['total_cost_usd']) { return $null }
    $u = $j.usage
    $in = 0
    if ($u) { $in = [long]($u.input_tokens ?? 0) + [long]($u.cache_read_input_tokens ?? 0) + [long]($u.cache_creation_input_tokens ?? 0) }
    @{
        Result    = [string]$j.result
        Cost      = [double]($j.total_cost_usd ?? 0)
        Seconds   = [Math]::Round([double]($j.duration_ms ?? 0) / 1000)
        Turns     = [int]($j.num_turns ?? 0)
        TokensIn  = $in
        TokensOut = [long]($u.output_tokens ?? 0)
        IsError   = [bool]$j.is_error
    }
}

# Adds one run's usage to the job's totals (a resumed job has several runs).
function Add-JobUsage {
    param([Parameter(Mandatory)][hashtable]$Job, [Parameter(Mandatory)][hashtable]$Usage)
    $Job.Meta['cost']       = '{0:0.0000}' -f ([double]($Job.Meta['cost'] ?? 0) + $Usage.Cost)
    $Job.Meta['duration']   = [long]($Job.Meta['duration'] ?? 0) + $Usage.Seconds
    $Job.Meta['turns']      = [int]($Job.Meta['turns'] ?? 0) + $Usage.Turns
    $Job.Meta['tokens_in']  = [long]($Job.Meta['tokens_in'] ?? 0) + $Usage.TokensIn
    $Job.Meta['tokens_out'] = [long]($Job.Meta['tokens_out'] ?? 0) + $Usage.TokensOut
}

function Format-Duration {
    param([long]$Seconds)
    if ($Seconds -lt 60) { return "${Seconds}s" }
    $t = [TimeSpan]::FromSeconds($Seconds)
    if ($t.TotalHours -ge 1) { return '{0}h {1}m' -f [int][Math]::Floor($t.TotalHours), $t.Minutes }
    '{0}m {1}s' -f $t.Minutes, $t.Seconds
}

# --- token limits --------------------------------------------------------------

# Text that means the run hit a usage limit rather than failing on its own.
$LimitPattern = '(usage|rate|session|weekly|5-hour)[ -]limit|limit (reached|exceeded|will reset)|hit your limit|' +
                'out of (tokens|credits)|credit balance is too low|resets? (at|in) \d'

function Test-LimitText {
    param([string]$Text)
    [bool]($Text -match $LimitPattern)
}

# When a limit message says tokens come back. Understands an epoch after `|`
# ("usage limit reached|1764273600"), a clock time ("resets 3pm", "resets at 3:30 PM"), and a
# duration ("resets in 2h 15m", "try again in 45 minutes"). Returns a local [datetime] or $null.
function Get-LimitResetTime {
    param([string]$Text, [datetime]$Now = (Get-Date))
    if (-not $Text) { return $null }
    if ($Text -match '\|(\d{10})\b') {
        return [DateTimeOffset]::FromUnixTimeSeconds([long]$Matches[1]).LocalDateTime
    }
    if ($Text -match '(?i)(?:resets?|try again)\s+in\s+(?:(\d+)\s*h(?:ours?|rs?)?)?\s*(?:(\d+)\s*m(?:in(?:utes?)?)?)?\b') {
        $h = [int]($Matches[1] ?? 0); $m = [int]($Matches[2] ?? 0)
        if ($h -or $m) { return $Now.AddHours($h).AddMinutes($m) }
    }
    if ($Text -match '(?i)resets?\s+(?:at\s+)?(\d{1,2})(?::(\d{2}))?\s*(am|pm)\b') {
        $hour = [int]$Matches[1] % 12
        if ($Matches[3] -ieq 'pm') { $hour += 12 }
        $at = $Now.Date.AddHours($hour).AddMinutes([int]($Matches[2] ?? 0))
        if ($at -le $Now) { $at = $at.AddDays(1) }
        return $at
    }
    $null
}

# .limit.json in the queue holds the known reset time while tokens are out.
function Get-QueueLimit {
    param([Parameter(Mandatory)][string]$QueueDir)
    $path = Join-Path $QueueDir '.limit.json'
    if (-not (Test-Path -LiteralPath $path)) { return $null }
    try { $reset = [datetime](Get-Content -LiteralPath $path -Raw | ConvertFrom-Json).reset } catch { return $null }
    if ($reset -le (Get-Date)) { Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue; return $null }
    $reset
}

function Set-QueueLimit {
    param([Parameter(Mandatory)][string]$QueueDir, [Parameter(Mandatory)][datetime]$Reset)
    @{ reset = $Reset.ToString('yyyy-MM-ddTHH:mm:ss'); seen = (Get-JobTimestamp) } | ConvertTo-Json |
        Set-Content -LiteralPath (Join-Path $QueueDir '.limit.json') -Encoding utf8
}

# Why a claimed job looks abandoned, or $null when it doesn't.
#  - a runner job on this PC whose process is gone
#  - anything else in working/ with no change to its file for StaleHours
function Get-JobStaleReason {
    param([hashtable]$Job, [int]$StaleHours = 4)
    if ($Job.Folder -ne 'working') { return $null }
    $localRunner = $Job.Meta['worker'] -like "runner:$($env:COMPUTERNAME):*"
    if ($localRunner -and $Job.Meta['pid']) {
        if (Get-Process -Id ([int]$Job.Meta['pid']) -ErrorAction SilentlyContinue) { return $null }
        return 'process gone'
    }
    $idle = (Get-Date) - (Get-Item -LiteralPath $Job.Path).LastWriteTime
    if ($idle.TotalHours -ge $StaleHours) { return "no activity for $([int]$idle.TotalHours)h" }
    $null
}

function Test-JobStale {
    param([hashtable]$Job, [int]$StaleHours = 4)
    [bool](Get-JobStaleReason -Job $Job -StaleHours $StaleHours)
}

# Requeues abandoned jobs, or fails them once they have used MaxAttempts. Returns what it did.
function Invoke-StaleReaper {
    param([Parameter(Mandatory)][string]$QueueDir, [int]$MaxAttempts = 3, [int]$StaleHours = 4)
    foreach ($job in Get-Jobs $QueueDir -Folders 'working') {
        $reason = Get-JobStaleReason -Job $job -StaleHours $StaleHours
        if (-not $reason) { continue }
        $attempts = [int]($job.Meta['attempts'] ?? 0)
        if ($attempts -lt $MaxAttempts) {
            [void](Set-JobStatus -Job $job -Status 'pending' -Event "requeued: stale ($reason), attempt $attempts of $MaxAttempts used" -Fields @{
                worker = ''; pid = ''; picked_up = ''; started = '' })
            "$($job.Id): requeued ($reason)"
        } else {
            Set-JobResult -Job $job -Text "Gave up after $attempts attempts - last one went stale ($reason). Check ``later log $($job.Id)``, then ``later retry $($job.Id)`` to try again."
            [void](Set-JobStatus -Job $job -Status 'failed' -Event "failed: stale ($reason) after $attempts attempts" -Fields @{
                pid = ''; finished = (Get-JobTimestamp) })
            "$($job.Id): failed after $attempts attempts ($reason)"
        }
    }
}

$PermissionChoices = @('allow-all', 'ask', 'read-only')

# --- settings ----------------------------------------------------------------

function Get-DefaultSettings {
    [ordered]@{
        workspace          = 'C:\workspace'
        include            = @()
        exclude            = @()
        requireGit         = $true
        showNone           = $true
        recentCount        = 3
        defaultRepo        = ''
        skipRepo           = $false
        defaultPermissions = 'allow-all'
        skipPermissions    = $false
        maxListRows        = 0
        maxAttempts        = 3
        staleHours         = 4
        command            = 'claude -p'
    }
}

# Splits a command line like 'copilot -p --allow-all-tools' into words; "quoted parts" stay whole.
function Split-CommandLine([string]$Line) {
    @([regex]::Matches($Line, '"([^"]*)"|(\S+)') | ForEach-Object {
        if ($_.Groups[1].Success) { $_.Groups[1].Value } else { $_.Groups[2].Value }
    })
}

# Turns the 'command' setting into what the runner starts. Claude runs get session, resume, and
# cost tracking on top; anything else gets the prompt on stdin and plain-text output is kept.
# Returns @{ Exe = <name>; Args = <string[]>; IsClaude = <bool> }.
function Resolve-RunCommand([string]$Line) {
    $words = Split-CommandLine $Line
    if (-not $words) { throw "Setting 'command' cannot be empty" }
    $exe = $words[0]
    @{
        Exe      = $exe
        Args     = @($words | Select-Object -Skip 1)
        IsClaude = [IO.Path]::GetFileNameWithoutExtension($exe) -eq 'claude'
    }
}

# Reads the settings file over the defaults. A missing file is fine; a broken one is an error.
# Returns @{ Settings = <ordered hashtable>; Warnings = <string[]> }.
function Read-LaterSettings {
    param([string]$Path)

    $settings = Get-DefaultSettings
    $warnings = [System.Collections.Generic.List[string]]::new()

    if (-not $Path -or -not (Test-Path -LiteralPath $Path)) {
        return @{ Settings = $settings; Warnings = @($warnings) }
    }

    try {
        $json = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json -AsHashtable
    }
    catch {
        throw "Could not read settings file ${Path}: $($_.Exception.Message)"
    }
    if ($null -eq $json) { return @{ Settings = $settings; Warnings = @($warnings) } }

    foreach ($key in $json.Keys) {
        if ($key.StartsWith('_')) { continue }   # "_comment" style keys are allowed
        if (-not $settings.Contains($key)) {
            $warnings.Add("unknown setting '$key' ignored")
            continue
        }
        $value = $json[$key]
        switch ($key) {
            { $_ -in 'include', 'exclude' } {
                $settings[$key] = @($value | Where-Object { $_ } | ForEach-Object { [string]$_ })
            }
            { $_ -in 'requireGit', 'showNone', 'skipRepo', 'skipPermissions' } {
                if ($value -isnot [bool]) { throw "Setting '$key' must be true or false" }
                $settings[$key] = $value
            }
            { $_ -in 'recentCount', 'maxListRows' } {
                if ($value -isnot [long] -and $value -isnot [int] -or $value -lt 0) {
                    throw "Setting '$key' must be a whole number, 0 or more"
                }
                $settings[$key] = [int]$value
            }
            { $_ -in 'maxAttempts', 'staleHours' } {
                if ($value -isnot [long] -and $value -isnot [int] -or $value -lt 1) {
                    throw "Setting '$key' must be a whole number, 1 or more"
                }
                $settings[$key] = [int]$value
            }
            'defaultPermissions' {
                if ($value -notin $PermissionChoices) {
                    throw "Setting 'defaultPermissions' must be one of: $($PermissionChoices -join ', ')"
                }
                $settings[$key] = $value
            }
            'defaultRepo' {
                if ($null -ne $value -and $value -isnot [string]) { throw "Setting 'defaultRepo' must be a repo folder name or 'none'" }
                $settings[$key] = ([string]$value).Trim()
            }
            'command' {
                if ($value -isnot [string] -or -not $value.Trim()) { throw "Setting 'command' must be the command line that starts your agent, e.g. 'claude -p'" }
                $settings[$key] = $value.Trim()
            }
            'workspace' {
                if (-not $value) { throw "Setting 'workspace' cannot be empty" }
                $settings[$key] = [Environment]::ExpandEnvironmentVariables([string]$value)
            }
        }
    }

    # Skipping a step means its default is used, so the default has to be there.
    if ($settings.skipRepo -and -not $settings.defaultRepo) {
        throw "Setting 'skipRepo' is true, so 'defaultRepo' needs a value: a repo folder name or 'none'"
    }
    if ($settings.skipPermissions -and -not $settings.defaultPermissions) {
        throw "Setting 'skipPermissions' is true, so 'defaultPermissions' needs a value: $($PermissionChoices -join ', ')"
    }

    return @{ Settings = $settings; Warnings = @($warnings) }
}
