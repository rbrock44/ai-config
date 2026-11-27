<#
Queues a prompt for an AI agent to pick up later (Claude, Copilot, anything that can read files).

Walks through: repo -> permissions -> prompt -> confirm, then writes one markdown file per prompt to
<workspace>\.prompt-queue\pending. The queue's README.md is copied from agent-instructions.md
next to this script and tells an agent how to work it.

The walkthrough draws full-screen in the terminal's alternate buffer and redraws in place, so
nothing piles up in scrollback. Tab / Shift+Tab move forward / back between steps.

Personal options live in later.settings.json next to this script (gitignored). Copy
later.settings.example.json to start one. -Workspace and -Settings override.

Dot-source the script to load its helpers without running the walkthrough.
#>
param(
    [Parameter(Position = 0)][string]$Command,
    [Parameter(Position = 1)][string]$Id,
    [string]$Workspace,
    [string]$Settings,
    # used by agents: claim / start / finish
    [string]$Worker,
    [string]$Session,
    [string]$Status,
    [string]$Result,
    # list / log
    [switch]$All,
    [switch]$Follow,
    # new / edit without the walkthrough
    [string]$Repo,
    [string]$Prompt,
    [string]$Permissions,
    # answer text (and anything else positional)
    [Parameter(Position = 2, ValueFromRemainingArguments)][string[]]$Rest
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'queue-jobs.ps1')

$AgentInstructions   = Join-Path $PSScriptRoot 'agent-instructions.md'
$DefaultSettingsPath = Join-Path $PSScriptRoot 'later.settings.json'

# --- repos and recents -------------------------------------------------------

function Test-NameMatch {
    param([string]$Name, [string[]]$Patterns)
    foreach ($pattern in $Patterns) { if ($Name -like $pattern) { return $true } }
    return $false
}

# Folder names under the workspace, after include/exclude. Always returns an array.
function Get-RepoNames {
    param(
        [string]$Workspace,
        [string[]]$Include = @(),
        [string[]]$Exclude = @(),
        [bool]$RequireGit = $true
    )
    $names = Get-ChildItem -LiteralPath $Workspace -Directory |
        Where-Object { -not $_.Name.StartsWith('.') } |
        Where-Object { -not $RequireGit -or (Test-Path (Join-Path $_.FullName '.git')) } |
        Where-Object { $Include.Count -eq 0 -or (Test-NameMatch $_.Name $Include) } |
        Where-Object { -not (Test-NameMatch $_.Name $Exclude) } |
        Sort-Object Name |
        ForEach-Object Name
    return , @($names)
}

# Recently queued repo names, most recent first. Missing or unreadable file means none.
function Get-RecentRepos {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return , @() }
    try {
        $data = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json
        return , @($data | Where-Object { $_ } | ForEach-Object { [string]$_ })
    }
    catch { return , @() }
}

function Add-RecentRepo {
    param([string]$Path, [string]$Name, [int]$Keep = 10)
    $list = @($Name) + @((Get-RecentRepos $Path) | Where-Object { $_ -ne $Name })
    $list = @($list | Select-Object -First $Keep)
    ConvertTo-Json -InputObject $list | Set-Content -LiteralPath $Path -Encoding utf8
}

# Picker items for step 1: none, then up to RecentCount recents, then every other repo.
function Get-RepoItems {
    param(
        [string]$Workspace,
        [string[]]$RepoNames,
        [string[]]$Recent = @(),
        [int]$RecentCount = 3,
        [bool]$ShowNone = $true
    )
    $pinned = [System.Collections.Generic.List[object]]::new()
    if ($ShowNone) { $pinned.Add(@{ Label = 'none'; Value = $null; Hint = "work from $Workspace" }) }

    $recentShown = @($Recent | Where-Object { $_ -in $RepoNames } | Select-Object -First $RecentCount)
    foreach ($name in $recentShown) {
        $pinned.Add(@{ Label = $name; Value = (Join-Path $Workspace $name); Hint = 'recent' })
    }

    $rest = @($RepoNames | Where-Object { $_ -notin $recentShown } |
        ForEach-Object { @{ Label = $_; Value = (Join-Path $Workspace $_) } })

    return @{ Pinned = @($pinned); Items = $rest }
}

# --- picker helpers ----------------------------------------------------------

# Items visible for a filter. Pinned first, then the rest; filtering searches both.
# Always returns an array - a single match must not unroll into a bare hashtable.
function Get-MatchingItems {
    param([object[]]$Items = @(), [object[]]$PinnedItems = @(), [string]$Filter)
    $all = @($PinnedItems) + @($Items)
    if (-not $Filter) { return , $all }
    $needle = $Filter.ToLowerInvariant()
    return , @($all | Where-Object { $_.Label.ToLowerInvariant().Contains($needle) })
}

# Clamps index into range and scrolls offset so the index is visible. Returns @(index, offset).
function Get-PickerWindow {
    param([int]$Index, [int]$Offset, [int]$Count, [int]$PageSize)
    if ($Count -le 0) { return @(0, 0) }
    $PageSize = [Math]::Max(1, $PageSize)
    $Index = [Math]::Min([Math]::Max($Index, 0), $Count - 1)
    if ($Index -lt $Offset) { $Offset = $Index }
    if ($Index -ge $Offset + $PageSize) { $Offset = $Index - $PageSize + 1 }
    $Offset = [Math]::Max(0, [Math]::Min($Offset, [Math]::Max(0, $Count - $PageSize)))
    return @($Index, $Offset)
}

# Strict yes/no. Returns 'yes', 'no', or $null for anything else (including blank).
function Test-ConfirmAnswer {
    param([string]$Answer)
    switch -Regex (($Answer ?? '').Trim()) {
        '^(?i)(y|yes)$' { return 'yes' }
        '^(?i)(n|no)$'  { return 'no' }
        default         { return $null }
    }
}

# Hard-wraps text to a width, keeping blank lines.
function Split-ToWidth {
    param([string]$Text, [int]$Width)
    $Width = [Math]::Max(1, $Width)
    $out = [System.Collections.Generic.List[string]]::new()
    foreach ($line in ($Text -split "`n")) {
        if ($line.Length -eq 0) { $out.Add(''); continue }
        for ($i = 0; $i -lt $line.Length; $i += $Width) {
            $out.Add($line.Substring($i, [Math]::Min($Width, $line.Length - $i)))
        }
    }
    return , @($out)
}

# --- screen ------------------------------------------------------------------

$Esc = [char]27
$Colors = @{
    Cyan = 36; Yellow = 33; Green = 32; Gray = 37; DarkGray = 90; Magenta = 35; Red = 91; White = 97
}

function New-Line { param([string]$Text = '', [string]$Color = 'Gray') @{ Text = $Text; Color = $Color } }

# Draws a whole frame from the top-left in one write, clearing what was there.
function Write-Frame {
    param([System.Collections.Generic.List[object]]$Lines, [string]$Footer)
    $width  = [Math]::Max(20, [Console]::WindowWidth - 1)
    $height = [Math]::Max(5, [Console]::WindowHeight)

    $body = @($Lines | Select-Object -First ($height - 2))
    $sb = [System.Text.StringBuilder]::new()
    [void]$sb.Append("$Esc[H")
    foreach ($line in $body) {
        $text = $line.Text
        if ($text.Length -gt $width) { $text = $text.Substring(0, $width) }
        [void]$sb.Append("$Esc[$($Colors[$line.Color])m$text$Esc[0m$Esc[K`r`n")
    }
    [void]$sb.Append("$Esc[J")
    if ($Footer) {
        if ($Footer.Length -gt $width) { $Footer = $Footer.Substring(0, $width) }
        [void]$sb.Append("$Esc[$height;1H$Esc[90m$Footer$Esc[0m")
    }
    [Console]::Write($sb.ToString())
}

# Title, step trail, and what has been picked so far. Shared top of every frame.
function Get-Header {
    param([int]$Step, [hashtable]$State)
    $lines = [System.Collections.Generic.List[object]]::new()
    $lines.Add((New-Line 'Queue a prompt for later' 'Magenta'))

    $names = @('repo', 'permissions', 'prompt', 'confirm')
    $skipped = if ($State.Skip) { $State.Skip } else { @{} }
    $trail = for ($i = 0; $i -lt $names.Count; $i++) {
        if ($skipped[$i]) { "($($names[$i]))" }
        elseif ($i -eq $Step) { "[$($names[$i])]" }
        else { " $($names[$i]) " }
    }
    $lines.Add((New-Line ('  ' + ($trail -join ' > ')) 'DarkGray'))

    $picked = @()
    if ($State.Repo)        { $picked += "repo: $($State.Repo.Label)$(if ($skipped[0]) { ' (default)' })" }
    if ($State.Permissions) { $picked += "permissions: $($State.Permissions)$(if ($skipped[1]) { ' (default)' })" }
    $lines.Add((New-Line ('  ' + ($picked -join '   ')) 'DarkGray'))
    $lines.Add((New-Line))
    return , $lines
}

function Test-Back    { param($Key) $Key.Key -eq 'Tab' -and ($Key.Modifiers -band [ConsoleModifiers]::Shift) }
function Test-Forward { param($Key) $Key.Key -eq 'Tab' -and -not ($Key.Modifiers -band [ConsoleModifiers]::Shift) }
function Test-Quit    {
    param($Key)
    $Key.Key -eq 'Escape' -or ($Key.Key -eq 'C' -and ($Key.Modifiers -band [ConsoleModifiers]::Control))
}

# --- steps -------------------------------------------------------------------
# Each step returns @{ Action = 'next' | 'back' | 'quit'; Value = ... }.

# Arrow-key picker. With -Filterable, typed characters narrow the list.
# Items are hashtables with Label, Value, and optional Hint.
function Select-Item {
    param(
        [int]$Step,
        [hashtable]$State,
        [string]$Title,
        [object[]]$Items,
        [object[]]$PinnedItems = @(),
        [string]$SelectedLabel,
        [switch]$Filterable,
        [int]$MaxRows = 0
    )

    $filter = ''
    $index  = 0
    $offset = 0
    if ($SelectedLabel) {
        $start = Get-MatchingItems -Items $Items -PinnedItems $PinnedItems
        for ($i = 0; $i -lt $start.Count; $i++) { if ($start[$i].Label -eq $SelectedLabel) { $index = $i; break } }
    }

    while ($true) {
        $header   = Get-Header -Step $Step -State $State
        $matching = Get-MatchingItems -Items $Items -PinnedItems $PinnedItems -Filter $filter

        # header + title + search + blank above, (n more) + footer below
        $pageSize = [Math]::Max(3, [Console]::WindowHeight - $header.Count - 5)
        if ($MaxRows -gt 0) { $pageSize = [Math]::Min($pageSize, $MaxRows) }
        $index, $offset = Get-PickerWindow -Index $index -Offset $offset -Count $matching.Count -PageSize $pageSize

        $lines = $header
        $lines.Add((New-Line $Title 'Cyan'))
        if ($Filterable) { $lines.Add((New-Line "  search: ${filter}_" 'Yellow')) }
        $lines.Add((New-Line))

        if ($matching.Count -eq 0) {
            $lines.Add((New-Line "    (no matches for '$filter')" 'DarkGray'))
        }
        $end = [Math]::Min($offset + $pageSize, $matching.Count)
        for ($i = $offset; $i -lt $end; $i++) {
            $item  = $matching[$i]
            $label = if ($item.Hint) { "$($item.Label)  - $($item.Hint)" } else { $item.Label }
            if ($i -eq $index) { $lines.Add((New-Line "  > $label" 'Green')) }
            else               { $lines.Add((New-Line "    $label" 'Gray')) }
        }
        $more = $matching.Count - $end
        if ($more -gt 0) { $lines.Add((New-Line "    ($more more)" 'DarkGray')) }

        $footer = 'up/down move  enter/tab next  shift+tab back  esc quit'
        if ($Filterable) { $footer = "type to search  backspace erase  $footer" }
        Write-Frame -Lines $lines -Footer $footer

        $key = [Console]::ReadKey($true)
        if (Test-Quit $key) { return @{ Action = 'quit' } }
        if (Test-Back $key) { return @{ Action = 'back' } }
        if ((Test-Forward $key) -or $key.Key -eq 'Enter') {
            if ($matching.Count -gt 0) { return @{ Action = 'next'; Value = $matching[$index] } }
            continue
        }
        switch ($key.Key) {
            'UpArrow'   { $index--; continue }
            'DownArrow' { $index++; continue }
            'PageUp'    { $index -= $pageSize; continue }
            'PageDown'  { $index += $pageSize; continue }
            'Home'      { $index = 0; continue }
            'End'       { $index = $matching.Count - 1; continue }
            'Backspace' {
                if ($Filterable -and $filter.Length -gt 0) {
                    $filter = $filter.Substring(0, $filter.Length - 1)
                    $index = 0; $offset = 0
                }
                continue
            }
        }
        if ($Filterable -and -not [char]::IsControl($key.KeyChar)) {
            $filter += $key.KeyChar
            $index = 0; $offset = 0
        }
    }
}

# Multi-line prompt editor. Enter starts a new line; Enter on a blank line, or Tab, finishes.
function Read-Prompt {
    param([int]$Step, [hashtable]$State, [string]$Initial)

    $lines   = [System.Collections.Generic.List[string]]::new()
    $current = ''
    if ($Initial) {
        $parts = $Initial -split "`n"
        for ($i = 0; $i -lt $parts.Count - 1; $i++) { $lines.Add($parts[$i]) }
        $current = $parts[-1]
    }
    $message = ''

    while ($true) {
        $width = [Math]::Max(20, [Console]::WindowWidth - 1) - 4
        $text  = (@($lines) + @("${current}_")) -join "`n"

        $frame = Get-Header -Step $Step -State $State
        $frame.Add((New-Line 'Prompt' 'Cyan'))
        $frame.Add((New-Line '  type the prompt. multiple lines ok. blank line or tab to finish' 'DarkGray'))
        $frame.Add((New-Line))

        $room    = [Math]::Max(3, [Console]::WindowHeight - $frame.Count - 3)
        $wrapped = Split-ToWidth -Text $text -Width $width
        if ($wrapped.Count -gt $room) {
            $frame.Add((New-Line "  ($($wrapped.Count - $room + 1) lines above)" 'DarkGray'))
            $wrapped = @($wrapped | Select-Object -Last ($room - 1))
        }
        foreach ($w in $wrapped) { $frame.Add((New-Line "    $w" 'White')) }
        if ($message) { $frame.Add((New-Line)); $frame.Add((New-Line "  $message" 'Yellow')) }
        Write-Frame -Lines $frame -Footer 'enter new line  enter on blank line/tab next  shift+tab back  esc quit'

        $key = [Console]::ReadKey($true)
        $message = ''
        $all = ((@($lines) + @($current)) -join "`n").TrimEnd()

        if (Test-Quit $key) { return @{ Action = 'quit' } }
        if (Test-Back $key) { return @{ Action = 'back'; Value = $all } }

        $finish = (Test-Forward $key) -or ($key.Key -eq 'Enter' -and [string]::IsNullOrWhiteSpace($current))
        if ($finish) {
            if ($all.Trim()) { return @{ Action = 'next'; Value = $all } }
            $message = 'prompt cannot be empty'
            $lines.Clear(); $current = ''
            continue
        }

        switch ($key.Key) {
            'Enter' { $lines.Add($current); $current = ''; continue }
            'Backspace' {
                if ($current.Length -gt 0) { $current = $current.Substring(0, $current.Length - 1) }
                elseif ($lines.Count -gt 0) { $current = $lines[-1]; $lines.RemoveAt($lines.Count - 1) }
                continue
            }
        }
        if (-not [char]::IsControl($key.KeyChar)) { $current += $key.KeyChar }
    }
}

# Summary plus a strict y/n question. Blank or anything else re-asks.
function Read-Confirm {
    param([int]$Step, [hashtable]$State)

    $answer  = ''
    $message = ''
    while ($true) {
        $width = [Math]::Max(20, [Console]::WindowWidth - 1) - 6
        $frame = Get-Header -Step $Step -State $State
        $frame.Add((New-Line 'Queue this?' 'Cyan'))
        $frame.Add((New-Line "  repo:        $($State.Repo.Label)"))
        $frame.Add((New-Line "  permissions: $($State.Permissions)"))
        $frame.Add((New-Line '  prompt:'))

        $room    = [Math]::Max(3, [Console]::WindowHeight - $frame.Count - 6)
        $wrapped = Split-ToWidth -Text $State.Prompt -Width $width
        if ($wrapped.Count -gt $room) {
            $wrapped = @($wrapped | Select-Object -First ($room - 1)) + @("... ($($wrapped.Count - $room + 1) more lines)")
        }
        foreach ($w in $wrapped) { $frame.Add((New-Line "      $w" 'Gray')) }
        $frame.Add((New-Line))
        $frame.Add((New-Line "  y/n: ${answer}_" 'Yellow'))
        if ($message) { $frame.Add((New-Line "  $message" 'Red')) }
        Write-Frame -Lines $frame -Footer 'type y, yes, n, or no then enter  shift+tab back  esc quit'

        $key = [Console]::ReadKey($true)
        if (Test-Quit $key) { return @{ Action = 'quit' } }
        if (Test-Back $key) { return @{ Action = 'back' } }
        if ($key.Key -eq 'Enter' -or (Test-Forward $key)) {
            $result = Test-ConfirmAnswer $answer
            if ($result) { return @{ Action = 'next'; Value = $result } }
            $message = if ($answer) { "'$answer' is not y, yes, n, or no" } else { 'an answer is required: y, yes, n, or no' }
            $answer = ''
            continue
        }
        if ($key.Key -eq 'Backspace') {
            if ($answer.Length -gt 0) { $answer = $answer.Substring(0, $answer.Length - 1) }
            continue
        }
        if (-not [char]::IsControl($key.KeyChar)) { $answer += $key.KeyChar; $message = '' }
    }
}

# --- walkthrough -------------------------------------------------------------

# The picker item for the defaultRepo setting: 'none', or a repo the picker can offer. $null when unset.
function Resolve-DefaultRepoItem {
    param([string]$DefaultRepo, [string]$Workspace, [string[]]$RepoNames = @())
    if (-not $DefaultRepo) { return $null }
    if ($DefaultRepo -eq 'none') { return @{ Label = 'none'; Value = $null; Hint = "work from $Workspace" } }
    if ($DefaultRepo -notin $RepoNames) {
        throw "Setting 'defaultRepo' is '$DefaultRepo', but no such repo is offered from $Workspace (check the name and include/exclude)"
    }
    @{ Label = $DefaultRepo; Value = (Join-Path $Workspace $DefaultRepo) }
}

# Next step in a direction, stepping over skipped ones. Stays put when there is nowhere to go back to.
function Get-NextStep {
    param([int]$Step, [int]$Direction, [hashtable]$Skip, [int]$Last = 3)
    $next = $Step + $Direction
    while ($next -ge 0 -and $next -le $Last -and $Skip[$next]) { $next += $Direction }
    if ($next -lt 0) { return $Step }
    $next
}

function Invoke-Later {
    param([string]$Workspace, [string]$SettingsPath)

    $loaded   = Read-LaterSettings -Path $SettingsPath
    $config   = $loaded.Settings
    foreach ($w in $loaded.Warnings) { Write-Warning "${SettingsPath}: $w" }
    if (-not $Workspace) { $Workspace = $config.workspace }
    if (-not (Test-Path -LiteralPath $Workspace)) { throw "Workspace not found: $Workspace" }

    $queueDir   = Join-Path $Workspace '.prompt-queue'
    $pendingDir = Join-Path $queueDir 'pending'
    $recentPath = Join-Path $queueDir '.recent-repos.json'

    Initialize-QueueDir $queueDir
    Update-QueueReadme $queueDir

    $names = Get-RepoNames -Workspace $Workspace -Include $config.include -Exclude $config.exclude -RequireGit $config.requireGit
    $repoItems = Get-RepoItems -Workspace $Workspace -RepoNames $names -Recent (Get-RecentRepos $recentPath) `
        -RecentCount $config.recentCount -ShowNone $config.showNone
    if (($repoItems.Pinned.Count + $repoItems.Items.Count) -eq 0) { throw "No repos to pick from in $Workspace - check include/exclude in settings" }

    $permissionItems = @(
        @{ Label = 'allow-all'; Value = 'allow-all'; Hint = 'act without asking' }
        @{ Label = 'ask';       Value = 'ask';       Hint = 'confirm before edits and commands' }
        @{ Label = 'read-only'; Value = 'read-only'; Hint = 'investigate and report, change nothing' }
    )

    # Defaults pre-select an answer; skip flags take it without showing the step.
    $skip  = @{ 0 = [bool]$config.skipRepo; 1 = [bool]$config.skipPermissions }
    $state = @{
        Repo        = Resolve-DefaultRepoItem -DefaultRepo $config.defaultRepo -Workspace $Workspace -RepoNames $names
        Permissions = if ($skip[1]) { $config.defaultPermissions } else { $null }
        Prompt      = ''
        Skip        = $skip
    }
    $step  = Get-NextStep -Step -1 -Direction 1 -Skip $skip
    $outcome = $null

    $ctrlC = [Console]::TreatControlCAsInput
    [Console]::Write("$Esc[?1049h$Esc[?25l")   # alternate screen, hide cursor
    [Console]::TreatControlCAsInput = $true
    try {
        while ($null -eq $outcome) {
            $result = switch ($step) {
                0 { Select-Item -Step 0 -State $state -Title 'Attach a repo?' -Filterable -MaxRows $config.maxListRows `
                        -PinnedItems $repoItems.Pinned -Items $repoItems.Items -SelectedLabel $state.Repo.Label }
                1 { Select-Item -Step 1 -State $state -Title 'Permissions' -Items $permissionItems `
                        -SelectedLabel ($state.Permissions ?? $config.defaultPermissions) }
                2 { Read-Prompt -Step 2 -State $state -Initial $state.Prompt }
                3 { Read-Confirm -Step 3 -State $state }
            }

            switch ($result.Action) {
                'quit' { $outcome = 'cancel' }
                'back' {
                    if ($step -eq 2) { $state.Prompt = $result.Value }
                    $step = Get-NextStep -Step $step -Direction -1 -Skip $skip
                }
                'next' {
                    switch ($step) {
                        0 { $state.Repo = $result.Value }
                        1 { $state.Permissions = $result.Value.Value }
                        2 { $state.Prompt = $result.Value }
                        3 { $outcome = if ($result.Value -eq 'yes') { 'queue' } else { 'cancel' } }
                    }
                    $step = Get-NextStep -Step $step -Direction 1 -Skip $skip
                }
            }
        }
    }
    finally {
        [Console]::TreatControlCAsInput = $ctrlC
        [Console]::Write("$Esc[?25h$Esc[?1049l")   # show cursor, back to main screen
    }

    if ($outcome -ne 'queue') {
        Write-Host 'Cancelled, nothing queued.' -ForegroundColor Yellow
        return 1
    }

    $repoName = if ($state.Repo.Value) { $state.Repo.Label } else { 'none' }
    $repoPath = if ($state.Repo.Value) { $state.Repo.Value } else { $Workspace }

    $job = New-Job -QueueDir $queueDir -Repo $repoName -Path $repoPath -Permissions $state.Permissions -Prompt $state.Prompt
    if ($state.Repo.Value) { Add-RecentRepo -Path $recentPath -Name $repoName }

    $count = @(Get-ChildItem -Path $pendingDir -Filter '*.md').Count
    Write-Host "Queued: $($job.Id)" -ForegroundColor Green
    Write-Host "  repo: $repoName   permissions: $($state.Permissions)" -ForegroundColor DarkGray
    Write-Host "  $count pending. Check on it with: later list / later show $($job.Id)" -ForegroundColor DarkGray
    return 0
}

# --- queue management ----------------------------------------------------------

# Copies agent-instructions.md to the queue's README.md, with this script's path filled in.
function Update-QueueReadme {
    param([string]$QueueDir)
    $text = (Get-Content -LiteralPath $AgentInstructions -Raw) -replace '\{\{LATER\}\}', ($PSCommandPath -replace '\\', '/')
    [IO.File]::WriteAllText((Join-Path $QueueDir 'README.md'), $text, [Text.UTF8Encoding]::new($false))
}

function Resolve-QueueDir {
    param([string]$Workspace, [string]$SettingsPath)
    if (-not $Workspace) { $Workspace = (Read-LaterSettings -Path $SettingsPath).Settings.workspace }
    $queueDir = Join-Path $Workspace '.prompt-queue'
    Initialize-QueueDir $queueDir
    $queueDir
}

$StatusColors = @{
    'pending' = 'Gray'; 'picked-up' = 'Cyan'; 'running' = 'Cyan'; 'done' = 'Green'
    'failed' = 'Red'; 'cancelled' = 'DarkGray'; 'stale' = 'Yellow'; 'needs-input' = 'Yellow'
}

function Get-JobAge {
    param([hashtable]$Job)
    $stamp = @($Job.Meta['finished'], $Job.Meta['started'], $Job.Meta['picked_up'], $Job.Meta['created']) |
        Where-Object { $_ } | Select-Object -First 1
    if (-not $stamp) { return '' }
    $span = (Get-Date) - [datetime]$stamp
    if ($span.TotalMinutes -lt 1) { 'now' }
    elseif ($span.TotalHours -lt 1) { '{0}m' -f [int]$span.TotalMinutes }
    elseif ($span.TotalDays -lt 1) { '{0}h' -f [int][Math]::Floor($span.TotalHours) }
    else { '{0}d' -f [int][Math]::Floor($span.TotalDays) }
}

function Show-JobList {
    param([string]$QueueDir, [switch]$All)
    $cutoff = (Get-Date).AddDays(-3)
    $jobs = @(Get-Jobs $QueueDir | Where-Object {
        $All -or $_.Folder -in 'pending', 'working', 'waiting', 'failed' -or
            ($_.Meta['finished'] -and [datetime]$_.Meta['finished'] -gt $cutoff)
    })
    if ($jobs.Count -eq 0) { Write-Host 'Queue is empty.' -ForegroundColor DarkGray; return 0 }

    Write-Host ('{0,-34} {1,-12} {2,-5} {3,-28} {4}' -f 'ID', 'STATUS', 'AGE', 'WORKER', 'PROMPT') -ForegroundColor DarkGray
    foreach ($job in $jobs) {
        $status = if (Test-JobStale $job) { 'stale' } else { $job.Meta['status'] }
        $prompt = ((Split-JobBody $job.Body)['Prompt'] -split "`n")[0]
        if ($prompt.Length -gt 50) { $prompt = $prompt.Substring(0, 47) + '...' }
        $worker = [string]$job.Meta['worker']
        if ($worker.Length -gt 28) { $worker = $worker.Substring(0, 25) + '...' }
        Write-Host ('{0,-34} ' -f $job.Id) -NoNewline
        Write-Host ('{0,-12} ' -f $status) -NoNewline -ForegroundColor ($StatusColors[$status] ?? 'Gray')
        Write-Host ('{0,-5} {1,-28} {2}' -f (Get-JobAge $job), $worker, $prompt)
    }
    $spent = ($jobs | ForEach-Object { [double]($_.Meta['cost'] ?? 0) } | Measure-Object -Sum).Sum
    if ($spent -gt 0) { Write-Host ("`nheadless runs above cost `${0:0.00}" -f $spent) -ForegroundColor DarkGray }
    if (-not $All) { Write-Host "`nfinished jobs older than 3 days hidden - later list -All" -ForegroundColor DarkGray }
    $limit = Get-QueueLimit $QueueDir
    if ($limit) { Write-Host "out of tokens until $($limit.ToString('ddd h:mm tt')) - the runner picks up again 2 min after" -ForegroundColor Yellow }
    0
}

function Show-Job {
    param([hashtable]$Job)
    $status = if (Test-JobStale $Job) { 'stale (process gone - later retry to requeue)' } else { $Job.Meta['status'] }
    Write-Host $Job.Id -ForegroundColor Magenta
    Write-Host ('  {0,-12} ' -f 'status') -NoNewline
    Write-Host $status -ForegroundColor ($StatusColors[$Job.Meta['status']] ?? 'Gray')
    foreach ($key in 'repo', 'path', 'permissions', 'worker', 'session', 'pid', 'attempts', 'created', 'picked_up', 'started', 'finished', 'log') {
        if ($Job.Meta[$key]) { Write-Host ('  {0,-12} {1}' -f $key, $Job.Meta[$key]) }
    }
    # Usage: headless runs report it; for others, show wall time from started to finished.
    if ($Job.Meta['cost']) {
        Write-Host ('  {0,-12} ${1}' -f 'cost', $Job.Meta['cost'])
        Write-Host ('  {0,-12} {1}  ({2} turns)' -f 'run time', (Format-Duration ([long]$Job.Meta['duration'])), $Job.Meta['turns'])
        Write-Host ('  {0,-12} {1:N0} in / {2:N0} out' -f 'tokens', [long]$Job.Meta['tokens_in'], [long]$Job.Meta['tokens_out'])
    } elseif ($Job.Meta['started'] -and $Job.Meta['finished']) {
        $wall = ([datetime]$Job.Meta['finished'] - [datetime]$Job.Meta['started']).TotalSeconds
        Write-Host ('  {0,-12} {1}  (wall clock, no usage recorded)' -f 'run time', (Format-Duration ([long]$wall)))
    }
    Write-Host "  file         $($Job.Path)" -ForegroundColor DarkGray

    $sections = Split-JobBody $Job.Body
    foreach ($name in $sections.Keys) {
        Write-Host ''
        Write-Host ($name -eq 'Prompt' ? 'Prompt' : $name) -ForegroundColor Cyan
        $sections[$name] -split "`n" | ForEach-Object { Write-Host "  $_" }
    }

    $log = $Job.Meta['log']
    if ($log -and (Test-Path -LiteralPath $log)) {
        Write-Host ''
        Write-Host 'Output (last 20 lines - later log for all)' -ForegroundColor Cyan
        Get-Content -LiteralPath $log -Tail 20 | ForEach-Object { Write-Host "  $_" -ForegroundColor Gray }
    }
    if ($Job.Meta['status'] -eq 'needs-input') {
        Write-Host ''
        Write-Host "Waiting on you. Answer with: later answer $($Job.Id) `"...`"" -ForegroundColor Yellow
    }
    if ($Job.Meta['session']) {
        Write-Host ''
        Write-Host "Full conversation: later resume $($Job.Id)" -ForegroundColor DarkGray
    }
    0
}

# Live view of `later list`, redrawn every few seconds in the alternate screen. q or Esc quits.
function Watch-JobList {
    param([string]$QueueDir, [switch]$All, [int]$Seconds = 2)
    if ([Console]::IsInputRedirected) { throw 'later watch needs an interactive terminal' }
    $ctrlC = [Console]::TreatControlCAsInput
    [Console]::Write("$Esc[?1049h$Esc[?25l")
    [Console]::TreatControlCAsInput = $true
    try {
        while ($true) {
            [Console]::Write("$Esc[H$Esc[J")
            Write-Host "later watch  -  $(Get-Date -Format 'HH:mm:ss')  -  every ${Seconds}s  -  q / Esc to quit" -ForegroundColor Magenta
            Write-Host ''
            [void](Show-JobList -QueueDir $QueueDir -All:$All)
            $until = (Get-Date).AddSeconds($Seconds)
            while ((Get-Date) -lt $until) {
                if ([Console]::KeyAvailable) {
                    $key = [Console]::ReadKey($true)
                    $ctrlCPressed = $key.Key -eq 'C' -and ($key.Modifiers -band [ConsoleModifiers]::Control)
                    if ($key.Key -in 'Q', 'Escape' -or $ctrlCPressed) { return 0 }
                    break   # any other key refreshes now
                }
                Start-Sleep -Milliseconds 100
            }
        }
    }
    finally {
        [Console]::TreatControlCAsInput = $ctrlC
        [Console]::Write("$Esc[?25h$Esc[?1049l")
    }
}

function Show-LaterHelp {
    @'
later                       queue a prompt (interactive walkthrough)
later new -Prompt "..." [-Repo <name>] [-Permissions allow-all|ask|read-only]
                            queue without the walkthrough. -Repo: none (default), name, or part of one
later edit <id> [-Prompt "..."]   change a pending job's prompt; no -Prompt opens it in $env:EDITOR
later list [-All]           jobs with status, age, worker. -All includes old finished ones
later watch [-All]          live list, refreshed every 2s. q or Esc quits, any other key refreshes
later show <id>             details, prompt, history, result, and the tail of its output
later log <id> [-Follow]    full output of a headless run. -Follow streams it while running
later resume <id>           open the job's Claude session to see or continue the conversation
later retry <id>            put a failed, done, cancelled, or stuck job back in pending
later cancel <id>           cancel a pending or running job (stops a headless run)
later answer <id> "text"    answer a needs-input job; the next run resumes its session with it

For agents working the queue:
later claim -Worker <name> [-Session <id>]       claim the oldest pending job, prints its file
later start <id> [-Worker <name>] [-Session <id>]   mark it running
later finish <id> -Status done|failed|needs-input -Result "summary"

<id> can be any unique part of the id, e.g. "retro" or "131736".
'@ | Write-Host
    0
}

# Queues a job straight from parameters. Repo is 'none', an exact folder name, or a unique part of one.
function New-JobFromArgs {
    param([string]$QueueDir, [string]$SettingsPath, [string]$RepoArg, [string]$PromptText, [string]$PermissionArg)
    $config    = (Read-LaterSettings -Path $SettingsPath).Settings
    $workspace = Split-Path $QueueDir -Parent
    if (-not $PromptText.Trim()) { throw 'later new needs -Prompt "..."' }

    $perm = if ($PermissionArg) { $PermissionArg } else { $config.defaultPermissions }
    if (-not $RepoArg) { $RepoArg = $config.defaultRepo }
    if ($perm -notin $PermissionChoices) { throw "-Permissions must be one of: $($PermissionChoices -join ', ')" }

    if (-not $RepoArg -or $RepoArg -eq 'none') {
        $repoName = 'none'; $repoPath = $workspace
    } else {
        $names = Get-RepoNames -Workspace $workspace -Include $config.include -Exclude $config.exclude -RequireGit $config.requireGit
        $hit = @($names | Where-Object { $_ -eq $RepoArg })
        if ($hit.Count -ne 1) { $hit = @($names | Where-Object { $_ -like "*$RepoArg*" }) }
        if ($hit.Count -eq 0) { throw "No repo matches '$RepoArg' in $workspace" }
        if ($hit.Count -gt 1) { throw "'$RepoArg' matches several repos: $($hit -join ', ')" }
        $repoName = $hit[0]; $repoPath = Join-Path $workspace $repoName
    }

    $job = New-Job -QueueDir $QueueDir -Repo $repoName -Path $repoPath -Permissions $perm -Prompt $PromptText
    if ($repoName -ne 'none') { Add-RecentRepo -Path (Join-Path $QueueDir '.recent-repos.json') -Name $repoName }
    Update-QueueReadme $QueueDir
    Write-Host "Queued: $($job.Id)  ($repoName, $perm)" -ForegroundColor Green
    0
}

# Replaces a pending job's prompt: from -Prompt, or by opening the file in an editor.
function Edit-JobPrompt {
    param([hashtable]$Job, [string]$PromptText)
    if ($Job.Meta['status'] -ne 'pending') { throw "$($Job.Id) is $($Job.Meta['status']) - only pending jobs can be edited" }

    if ($PromptText) {
        $sections = Split-JobBody $Job.Body
        $sections['Prompt'] = $PromptText.Trim()
        $Job.Body = Join-JobBody $sections
    } else {
        $editor = if ($env:EDITOR) { $env:EDITOR } elseif (Get-Command code -ErrorAction SilentlyContinue) { 'code --wait' } else { 'notepad' }
        $exe, $editorArgs = $editor -split ' ', 2
        $argList = @($editorArgs | Where-Object { $_ }) + "`"$($Job.Path)`""
        Start-Process -FilePath $exe -ArgumentList $argList -Wait -NoNewWindow
        $reread = Read-Job $Job.Path
        if (-not $reread.Meta['status']) { throw "Frontmatter in $($Job.Path) no longer parses - fix it by hand" }
        $Job.Meta = $reread.Meta
        $Job.Body = $reread.Body
    }
    Add-JobEvent -Job $Job -Text 'prompt edited'
    Save-Job $Job
    Write-Host "Updated $($Job.Id)" -ForegroundColor Green
    0
}

function Invoke-LaterCommand {
    param([string]$Command, [string]$Id, [string]$QueueDir, [string]$SettingsPath)

    $needsId = 'show', 'log', 'resume', 'retry', 'cancel', 'start', 'finish', 'answer', 'edit'
    if ($Command -in $needsId -and -not $Id) { throw "later $Command needs a job id. Try: later list" }
    $job = if ($Command -in $needsId) { Find-Job $QueueDir $Id } else { $null }

    switch ($Command) {
        { $_ -in 'list', 'ls' } { return Show-JobList -QueueDir $QueueDir -All:$All }
        'watch' { return Watch-JobList -QueueDir $QueueDir -All:$All }
        'show' { return Show-Job $job }
        'log' {
            $log = $job.Meta['log']
            if (-not $log -or -not (Test-Path -LiteralPath $log)) {
                Write-Host "No output log for $($job.Id) - only headless runs write one." -ForegroundColor Yellow
                if ($job.Meta['session']) { Write-Host "Its conversation: later resume $($job.Id)" -ForegroundColor DarkGray }
                return 1
            }
            if ($Follow) { Get-Content -LiteralPath $log -Wait | Out-Host } else { Get-Content -LiteralPath $log | Out-Host }
            return 0
        }
        'resume' {
            if (-not $job.Meta['session']) { throw "$($job.Id) has no recorded Claude session" }
            $dir = if ($job.Meta['path'] -and (Test-Path -LiteralPath $job.Meta['path'])) { $job.Meta['path'] } else { Split-Path $QueueDir -Parent }
            # Start-Process keeps claude on this console; & inside a function would capture its output.
            $proc = Start-Process -FilePath (Get-Command claude.cmd).Source -ArgumentList '--resume', $job.Meta['session'] `
                -WorkingDirectory $dir -NoNewWindow -Wait -PassThru
            return $proc.ExitCode
        }
        'retry' {
            if ($job.Meta['status'] -eq 'pending') { Write-Host "$($job.Id) is already pending." -ForegroundColor DarkGray; return 0 }
            if ($job.Meta['status'] -eq 'running' -and -not (Test-JobStale $job)) {
                throw "$($job.Id) is running. Cancel it first: later cancel $($job.Id)"
            }
            [void](Set-JobStatus -Job $job -Status 'pending' -Event "requeued by user (was $($job.Meta['status'])), attempts reset" -Fields @{
                worker = ''; session = ''; pid = ''; picked_up = ''; started = ''; finished = ''; attempts = 0; answer_pending = '' })
            Write-Host "Requeued $($job.Id)" -ForegroundColor Green
            return 0
        }
        'cancel' {
            if ($job.Folder -notin 'pending', 'working', 'waiting') { throw "$($job.Id) is $($job.Meta['status']), nothing to cancel" }
            if ($job.Meta['status'] -eq 'running' -and $job.Meta['pid'] -and -not (Test-JobStale $job) -and
                $job.Meta['worker'] -like "runner:$($env:COMPUTERNAME):*") {
                & taskkill /PID $job.Meta['pid'] /T /F | Out-Null
            }
            [void](Set-JobStatus -Job $job -Status 'cancelled' -Event 'cancelled by user' -Fields @{ finished = (Get-JobTimestamp) })
            Write-Host "Cancelled $($job.Id)" -ForegroundColor Yellow
            return 0
        }
        'claim' {
            if (-not $Worker) { throw 'later claim needs -Worker <name>, e.g. -Worker session:<session id>' }
            $claimed = Invoke-JobClaim -QueueDir $QueueDir -Worker $Worker -Session $Session
            if (-not $claimed) { [Console]::Out.WriteLine('Nothing pending.'); return 1 }
            [Console]::Out.WriteLine($claimed.Path)
            return 0
        }
        'start' {
            $fields = @{ started = (Get-JobTimestamp) }
            if ($Worker)  { $fields.worker = $Worker }
            if ($Session) { $fields.session = $Session }
            [void](Set-JobStatus -Job $job -Status 'running' -Event "started by $($Worker ? $Worker : $job.Meta['worker'])" -Fields $fields)
            return 0
        }
        'finish' {
            if ($Status -notin 'done', 'failed', 'needs-input') { throw 'later finish needs -Status done, failed, or needs-input' }
            if ($Result) { Set-JobResult -Job $job -Text $Result }
            $finished = if ($Status -eq 'needs-input') { '' } else { Get-JobTimestamp }
            [void](Set-JobStatus -Job $job -Status $Status -Fields @{ finished = $finished; pid = '' })
            return 0
        }
        'new'  { return New-JobFromArgs -QueueDir $QueueDir -SettingsPath $SettingsPath -RepoArg $Repo -PromptText $Prompt -PermissionArg $Permissions }
        'edit' { return Edit-JobPrompt -Job $job -PromptText $Prompt }
        'answer' {
            $text = if ($Result) { $Result } else { $Rest -join ' ' }
            if (-not $text) { throw "later answer needs the answer text: later answer $($job.Id) `"...`"" }
            [void](Add-JobAnswer -Job $job -Text $text)
            Write-Host "Answered $($job.Id) - back in pending, the next run resumes its session" -ForegroundColor Green
            return 0
        }
        { $_ -in 'help', '-h', '--help', '?' } { return Show-LaterHelp }
        default { throw "Unknown command '$Command'. Try: later help" }
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    $settingsPath = if ($Settings) { $Settings } else { $DefaultSettingsPath }
    if (-not $Command -or ($Command -eq 'new' -and -not $Prompt)) {
        exit (Invoke-Later -Workspace $Workspace -SettingsPath $settingsPath)
    }
    $queueDir = Resolve-QueueDir -Workspace $Workspace -SettingsPath $settingsPath
    exit (Invoke-LaterCommand -Command $Command -Id $Id -QueueDir $queueDir -SettingsPath $settingsPath)
}
