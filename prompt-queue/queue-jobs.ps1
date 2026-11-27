<#
Shared job helpers for the prompt queue. Dot-source it: `. "$PSScriptRoot\queue-jobs.ps1"`.

A job is one markdown file. The folder it sits in is the coarse state, and moving the file is
the claim - a move only succeeds once, so two workers can never take the same job.

  pending/    status: pending
  working/    status: picked-up (claimed) or running (agent started)
  done/       status: done
  failed/     status: failed
  cancelled/  status: cancelled

Frontmatter holds who has it and when; a `## History` section records every change; agents add
`## Result`. Headless runs write their output to logs/<id>.log.
#>

$JobStatusFolder = [ordered]@{
    'pending'   = 'pending'
    'picked-up' = 'working'
    'running'   = 'working'
    'done'      = 'done'
    'failed'    = 'failed'
    'cancelled' = 'cancelled'
}
$JobFolders = @('pending', 'working', 'done', 'failed', 'cancelled')
$JobFields  = @('id', 'created', 'repo', 'path', 'permissions', 'status', 'worker', 'session', 'pid',
                'attempts', 'picked_up', 'started', 'finished', 'log')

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
        try {
            return Set-JobStatus -Job $job -Status 'picked-up' -Event "picked-up by $Worker (attempt $attempts)" -Fields @{
                worker = $Worker; session = $Session; pid = ''; attempts = $attempts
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

# True when a running job's process is known to be gone (only checkable for runs on this PC).
function Test-JobStale {
    param([hashtable]$Job)
    if ($Job.Meta['status'] -ne 'running' -or -not $Job.Meta['pid']) { return $false }
    if ($Job.Meta['worker'] -notlike "runner:$($env:COMPUTERNAME):*") { return $false }
    -not (Get-Process -Id ([int]$Job.Meta['pid']) -ErrorAction SilentlyContinue)
}
