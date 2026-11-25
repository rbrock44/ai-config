<#
Queues a prompt for an AI agent to pick up later (Claude, Copilot, anything that can read files).

Walks through: repo -> permissions -> prompt -> confirm, then writes one markdown file per prompt to
<workspace>\.prompt-queue\pending. The queue's README.md is copied from agent-instructions.md
next to this script and tells an agent how to work it.
#>
param(
    [string]$Workspace = 'C:\workspace'
)

$ErrorActionPreference = 'Stop'

$QueueDir   = Join-Path $Workspace '.prompt-queue'
$PendingDir = Join-Path $QueueDir 'pending'

$AgentInstructions = Join-Path $PSScriptRoot 'agent-instructions.md'

function Initialize-Queue {
    foreach ($dir in @($QueueDir, $PendingDir, (Join-Path $QueueDir 'working'), (Join-Path $QueueDir 'done'), (Join-Path $QueueDir 'failed'))) {
        if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir | Out-Null }
    }
    # Always refresh, so edits to agent-instructions.md in the repo reach the queue.
    Copy-Item -Path $AgentInstructions -Destination (Join-Path $QueueDir 'README.md') -Force
}

# Arrow-key picker. With -Filterable, typed characters narrow the list.
# Items are hashtables with Label, Value, and optional Hint. Returns the chosen item; Esc exits.
function Select-Item {
    param(
        [string]$Title,
        [object[]]$Items,
        [object[]]$PinnedItems = @(),
        [switch]$Filterable,
        [int]$PageSize = 15
    )

    $filter   = ''
    $index    = 0
    $offset   = 0
    $height   = $PageSize + 4
    $width    = [Math]::Max(20, [Console]::WindowWidth - 1)

    # Reserve space so the redraw region doesn't shift when the buffer scrolls.
    1..$height | ForEach-Object { [Console]::WriteLine() }
    $top = [Console]::CursorTop - $height
    [Console]::CursorVisible = $false

    try {
        while ($true) {
            $matching = if ($filter) {
                @($Items | Where-Object { $_.Label -like "*$filter*" })
            } else {
                @($PinnedItems) + @($Items)
            }

            if ($matching.Count -eq 0) { $index = 0 } else { $index = [Math]::Min([Math]::Max($index, 0), $matching.Count - 1) }
            if ($index -lt $offset) { $offset = $index }
            if ($index -ge $offset + $PageSize) { $offset = $index - $PageSize + 1 }

            $lines = [System.Collections.Generic.List[object]]::new()
            $lines.Add(@{ Text = $Title; Color = 'Cyan' })
            if ($Filterable) {
                $lines.Add(@{ Text = "  search: ${filter}_"; Color = 'Yellow' })
            } else {
                $lines.Add(@{ Text = ''; Color = 'Gray' })
            }

            if ($matching.Count -eq 0) {
                $lines.Add(@{ Text = '    (no matches)'; Color = 'DarkGray' })
            }
            for ($i = $offset; $i -lt [Math]::Min($offset + $PageSize, $matching.Count); $i++) {
                $item  = $matching[$i]
                $label = if ($item.Hint) { "$($item.Label)  - $($item.Hint)" } else { $item.Label }
                if ($i -eq $index) {
                    $lines.Add(@{ Text = "  > $label"; Color = 'Green' })
                } else {
                    $lines.Add(@{ Text = "    $label"; Color = 'Gray' })
                }
            }

            $more = $matching.Count - $offset - $PageSize
            $footer = if ($Filterable) { 'up/down move  enter select  type to search  backspace erase  esc quit' } else { 'up/down move  enter select  esc quit' }
            if ($more -gt 0) { $footer = "($more more)  $footer" }
            while ($lines.Count -lt $height - 1) { $lines.Add(@{ Text = ''; Color = 'Gray' }) }
            $lines.Add(@{ Text = $footer; Color = 'DarkGray' })

            [Console]::SetCursorPosition(0, $top)
            foreach ($line in $lines) {
                $text = $line.Text
                if ($text.Length -gt $width) { $text = $text.Substring(0, $width) }
                Write-Host $text.PadRight($width) -ForegroundColor $line.Color
            }

            $key = [Console]::ReadKey($true)
            switch ($key.Key) {
                'UpArrow'   { $index-- }
                'DownArrow' { $index++ }
                'PageUp'    { $index -= $PageSize }
                'PageDown'  { $index += $PageSize }
                'Home'      { $index = 0 }
                'End'       { $index = $matching.Count - 1 }
                'Enter'     {
                    if ($matching.Count -gt 0) {
                        [Console]::SetCursorPosition(0, $top + $height)
                        return $matching[$index]
                    }
                }
                'Escape'    {
                    [Console]::SetCursorPosition(0, $top + $height)
                    Write-Host 'Cancelled, nothing queued.' -ForegroundColor Yellow
                    exit 1
                }
                'Backspace' {
                    if ($Filterable -and $filter.Length -gt 0) {
                        $filter = $filter.Substring(0, $filter.Length - 1)
                        $index = 0; $offset = 0
                    }
                }
                default {
                    if ($Filterable -and -not [char]::IsControl($key.KeyChar)) {
                        $filter += $key.KeyChar
                        $index = 0; $offset = 0
                    }
                }
            }
        }
    }
    finally {
        [Console]::CursorVisible = $true
    }
}

function Read-Prompt {
    Write-Host ''
    Write-Host 'Prompt' -ForegroundColor Cyan
    Write-Host '  type the prompt. multiple lines ok. blank line to finish' -ForegroundColor DarkGray
    $lines = [System.Collections.Generic.List[string]]::new()
    while ($true) {
        $line = Read-Host '  '
        if ([string]::IsNullOrWhiteSpace($line)) {
            if ($lines.Count -gt 0) { break }
            Write-Host '  prompt cannot be empty' -ForegroundColor Yellow
            continue
        }
        $lines.Add($line)
    }
    return ($lines -join "`n")
}

# --- walkthrough -------------------------------------------------------------

Push-Location $Workspace
try {
    Initialize-Queue

    Write-Host ''
    Write-Host 'Queue a prompt for later' -ForegroundColor Magenta
    Write-Host "  workspace: $Workspace" -ForegroundColor DarkGray
    Write-Host ''

    # 1. repo
    $repos = Get-ChildItem -Path $Workspace -Directory |
        Where-Object { Test-Path (Join-Path $_.FullName '.git') } |
        Sort-Object Name |
        ForEach-Object { @{ Label = $_.Name; Value = $_.FullName } }

    $repo = Select-Item -Title 'Attach a repo?' -Filterable `
        -PinnedItems @(@{ Label = 'none'; Value = $null; Hint = "work from $Workspace" }) `
        -Items $repos

    # 2. permissions
    $permissions = Select-Item -Title 'Permissions' -Items @(
        @{ Label = 'allow-all'; Value = 'allow-all'; Hint = 'act without asking' }
        @{ Label = 'ask';       Value = 'ask';       Hint = 'confirm before edits and commands' }
        @{ Label = 'read-only'; Value = 'read-only'; Hint = 'investigate and report, change nothing' }
    )

    # 3. prompt
    $prompt = Read-Prompt

    # 4. confirm
    $repoName = if ($repo.Value) { $repo.Label } else { 'none' }
    $repoPath = if ($repo.Value) { $repo.Value } else { $Workspace }

    Write-Host ''
    Write-Host 'Queue this?' -ForegroundColor Cyan
    Write-Host "  repo:        $repoName"
    Write-Host "  permissions: $($permissions.Value)"
    Write-Host '  prompt:'
    $prompt -split "`n" | ForEach-Object { Write-Host "    $_" -ForegroundColor Gray }
    $answer = Read-Host '  [Y/n]'
    if ($answer -and $answer -notmatch '^(y|yes)$') {
        Write-Host 'Cancelled, nothing queued.' -ForegroundColor Yellow
        exit 1
    }

    # 5. write
    $now  = Get-Date
    $file = Join-Path $PendingDir ('{0}_{1}.md' -f $now.ToString('yyyy-MM-dd_HHmmss'), $repoName)
    $content = @"
---
created: $($now.ToString('yyyy-MM-ddTHH:mm:ss'))
repo: $repoName
path: $repoPath
permissions: $($permissions.Value)
status: pending
---

$prompt
"@
    Set-Content -Path $file -Value $content -Encoding utf8

    $count = @(Get-ChildItem -Path $PendingDir -Filter '*.md').Count
    Write-Host ''
    Write-Host "Queued: $file" -ForegroundColor Green
    Write-Host "  $count pending. When tokens are back: work the queue in $QueueDir" -ForegroundColor DarkGray
}
finally {
    Pop-Location
}
