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
    [string]$Workspace,
    [string]$Settings
)

$ErrorActionPreference = 'Stop'

$AgentInstructions   = Join-Path $PSScriptRoot 'agent-instructions.md'
$DefaultSettingsPath = Join-Path $PSScriptRoot 'later.settings.json'
$PermissionChoices   = @('allow-all', 'ask', 'read-only')

# --- settings ----------------------------------------------------------------

function Get-DefaultSettings {
    [ordered]@{
        workspace          = 'C:\workspace'
        include            = @()
        exclude            = @()
        requireGit         = $true
        showNone           = $true
        recentCount        = 3
        defaultPermissions = 'allow-all'
        maxListRows        = 0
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
            { $_ -in 'requireGit', 'showNone' } {
                if ($value -isnot [bool]) { throw "Setting '$key' must be true or false" }
                $settings[$key] = $value
            }
            { $_ -in 'recentCount', 'maxListRows' } {
                if ($value -isnot [long] -and $value -isnot [int] -or $value -lt 0) {
                    throw "Setting '$key' must be a whole number, 0 or more"
                }
                $settings[$key] = [int]$value
            }
            'defaultPermissions' {
                if ($value -notin $PermissionChoices) {
                    throw "Setting 'defaultPermissions' must be one of: $($PermissionChoices -join ', ')"
                }
                $settings[$key] = $value
            }
            'workspace' {
                if (-not $value) { throw "Setting 'workspace' cannot be empty" }
                $settings[$key] = [Environment]::ExpandEnvironmentVariables([string]$value)
            }
        }
    }

    return @{ Settings = $settings; Warnings = @($warnings) }
}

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
    $trail = for ($i = 0; $i -lt $names.Count; $i++) {
        if ($i -eq $Step) { "[$($names[$i])]" } else { " $($names[$i]) " }
    }
    $lines.Add((New-Line ('  ' + ($trail -join ' > ')) 'DarkGray'))

    $picked = @()
    if ($State.Repo)        { $picked += "repo: $($State.Repo.Label)" }
    if ($State.Permissions) { $picked += "permissions: $($State.Permissions)" }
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

    foreach ($dir in @($queueDir, $pendingDir, (Join-Path $queueDir 'working'), (Join-Path $queueDir 'done'), (Join-Path $queueDir 'failed'))) {
        if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir | Out-Null }
    }
    # Always refresh, so edits to agent-instructions.md in the repo reach the queue.
    Copy-Item -Path $AgentInstructions -Destination (Join-Path $queueDir 'README.md') -Force

    $names = Get-RepoNames -Workspace $Workspace -Include $config.include -Exclude $config.exclude -RequireGit $config.requireGit
    $repoItems = Get-RepoItems -Workspace $Workspace -RepoNames $names -Recent (Get-RecentRepos $recentPath) `
        -RecentCount $config.recentCount -ShowNone $config.showNone
    if (($repoItems.Pinned.Count + $repoItems.Items.Count) -eq 0) { throw "No repos to pick from in $Workspace - check include/exclude in settings" }

    $permissionItems = @(
        @{ Label = 'allow-all'; Value = 'allow-all'; Hint = 'act without asking' }
        @{ Label = 'ask';       Value = 'ask';       Hint = 'confirm before edits and commands' }
        @{ Label = 'read-only'; Value = 'read-only'; Hint = 'investigate and report, change nothing' }
    )

    $state = @{ Repo = $null; Permissions = $null; Prompt = '' }
    $step  = 0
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
                    $step = [Math]::Max(0, $step - 1)
                }
                'next' {
                    switch ($step) {
                        0 { $state.Repo = $result.Value }
                        1 { $state.Permissions = $result.Value.Value }
                        2 { $state.Prompt = $result.Value }
                        3 { $outcome = if ($result.Value -eq 'yes') { 'queue' } else { 'cancel' } }
                    }
                    $step++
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

    $now  = Get-Date
    $file = Join-Path $pendingDir ('{0}_{1}.md' -f $now.ToString('yyyy-MM-dd_HHmmss'), $repoName)
    $content = @"
---
created: $($now.ToString('yyyy-MM-ddTHH:mm:ss'))
repo: $repoName
path: $repoPath
permissions: $($state.Permissions)
status: pending
---

$($state.Prompt)
"@
    Set-Content -Path $file -Value $content -Encoding utf8
    if ($state.Repo.Value) { Add-RecentRepo -Path $recentPath -Name $repoName }

    $count = @(Get-ChildItem -Path $pendingDir -Filter '*.md').Count
    Write-Host "Queued: $file" -ForegroundColor Green
    Write-Host "  repo: $repoName   permissions: $($state.Permissions)" -ForegroundColor DarkGray
    Write-Host "  $count pending. When tokens are back: work the queue in $queueDir" -ForegroundColor DarkGray
    return 0
}

if ($MyInvocation.InvocationName -ne '.') {
    $settingsPath = if ($Settings) { $Settings } else { $DefaultSettingsPath }
    exit (Invoke-Later -Workspace $Workspace -SettingsPath $settingsPath)
}
