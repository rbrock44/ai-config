BeforeAll {
    # Dot-sourcing loads the helpers without starting the walkthrough.
    . (Join-Path $PSScriptRoot '..' 'queue-prompt.ps1')
}

Describe 'Get-MatchingItems' {
    BeforeAll {
        $script:items  = @('ai-config', 'retro-board', 'puzzles', 'blog') | ForEach-Object { @{ Label = $_; Value = "C:\w\$_" } }
        $script:pinned = @(@{ Label = 'none'; Value = $null })
    }
    It 'keeps a single match as an array' {
        # Regression: one match used to unroll into a bare hashtable and draw a blank row.
        $m = Get-MatchingItems -Items $items -PinnedItems $pinned -Filter 'retro'
        , $m | Should -BeOfType [array]
        $m.Count | Should -Be 1
        $m[0].Label | Should -Be 'retro-board'
    }
    It 'ignores case' { (Get-MatchingItems -Items $items -PinnedItems $pinned -Filter 'RETRO').Count | Should -Be 1 }
    It 'returns an empty array for no match' { (Get-MatchingItems -Items $items -PinnedItems $pinned -Filter 'zzz').Count | Should -Be 0 }
    It 'treats wildcard characters literally' { (Get-MatchingItems -Items $items -PinnedItems $pinned -Filter '[').Count | Should -Be 0 }
    It 'lists pinned first with no filter' {
        $m = Get-MatchingItems -Items $items -PinnedItems $pinned
        $m.Count | Should -Be 5
        $m[0].Label | Should -Be 'none'
    }
}

Describe 'Get-PickerWindow' {
    It 'clamps the index' {
        $i, $o = Get-PickerWindow -Index 5 -Offset 0 -Count 1 -PageSize 10
        $i | Should -Be 0; $o | Should -Be 0
    }
    It 'scrolls to keep the index visible' {
        $i, $o = Get-PickerWindow -Index 12 -Offset 0 -Count 20 -PageSize 10
        $i | Should -Be 12; $o | Should -Be 3
    }
    It 'resets the offset when the list shrinks' {
        $i, $o = Get-PickerWindow -Index 2 -Offset 15 -Count 4 -PageSize 10
        $o | Should -Be 0
    }
}

Describe 'Test-ConfirmAnswer' {
    It 'accepts <a> as yes' -ForEach @(@{ a = 'y' }, @{ a = 'Y' }, @{ a = 'yes' }, @{ a = 'YES' }, @{ a = ' yes ' }) {
        Test-ConfirmAnswer $a | Should -Be 'yes'
    }
    It 'accepts <a> as no' -ForEach @(@{ a = 'n' }, @{ a = 'no' }, @{ a = 'No' }) {
        Test-ConfirmAnswer $a | Should -Be 'no'
    }
    It "rejects '<a>'" -ForEach @(@{ a = '' }, @{ a = '  ' }, @{ a = 'ye' }, @{ a = 'yess' }, @{ a = 'nope' }, @{ a = 'x' }) {
        Test-ConfirmAnswer $a | Should -BeNullOrEmpty
    }
}

Describe 'Repos and recents' {
    BeforeAll {
        $script:ws = Join-Path $TestDrive 'ws'
        'ai-config', 'retro-board', 'puzzles', 'blog', 'client-x' | ForEach-Object { New-Item -ItemType Directory (Join-Path $ws "$_\.git") -Force | Out-Null }
        New-Item -ItemType Directory (Join-Path $ws 'not-a-repo') | Out-Null
    }
    It 'lists git repos only by default' { (Get-RepoNames -Workspace $ws) -join ',' | Should -Be 'ai-config,blog,client-x,puzzles,retro-board' }
    It 'lists every folder with requireGit off' {
        $names = Get-RepoNames -Workspace $ws -RequireGit $false
        $names | Should -Contain 'not-a-repo'
    }
    It 'applies exclude' {
        $names = Get-RepoNames -Workspace $ws -Exclude @('client-*')
        $names | Should -Not -Contain 'client-x'
        $names.Count | Should -Be 4
    }
    It 'applies include' { (Get-RepoNames -Workspace $ws -Include @('retro*', 'blog')) -join ',' | Should -Be 'blog,retro-board' }

    It 'keeps recents newest first without duplicates' {
        $rp = Join-Path $TestDrive 'recent.json'
        Add-RecentRepo $rp 'blog'; Add-RecentRepo $rp 'puzzles'; Add-RecentRepo $rp 'blog'
        (Get-RecentRepos $rp) -join ',' | Should -Be 'blog,puzzles'
    }
    It 'ignores a corrupt recents file' {
        $rp = Join-Path $TestDrive 'bad-recent.json'
        'garbage{' | Set-Content $rp
        (Get-RecentRepos $rp).Count | Should -Be 0
    }
    It 'pins recents under none and removes them from the rest' {
        $names = Get-RepoNames -Workspace $ws
        $ri = Get-RepoItems -Workspace $ws -RepoNames $names -Recent @('gone', 'puzzles', 'blog', 'retro-board') -RecentCount 3
        ($ri.Pinned | ForEach-Object Label) -join ',' | Should -Be 'none,puzzles,blog,retro-board'
        ($ri.Items | ForEach-Object Label) -join ',' | Should -Be 'ai-config,client-x'
    }
}

Describe 'Step defaults and skipping' {
    It 'walks forward over skipped steps' {
        Get-NextStep -Step -1 -Direction 1 -Skip @{ 0 = $true; 1 = $true } | Should -Be 2
        Get-NextStep -Step 0 -Direction 1 -Skip @{ 1 = $true } | Should -Be 2
        Get-NextStep -Step 0 -Direction 1 -Skip @{} | Should -Be 1
    }
    It 'walks back over skipped steps and stops at the first shown one' {
        Get-NextStep -Step 2 -Direction -1 -Skip @{ 1 = $true } | Should -Be 0
        Get-NextStep -Step 2 -Direction -1 -Skip @{ 0 = $true; 1 = $true } | Should -Be 2
    }
    It 'resolves defaultRepo' {
        (Resolve-DefaultRepoItem -DefaultRepo 'none' -Workspace 'C:\w').Label | Should -Be 'none'
        (Resolve-DefaultRepoItem -DefaultRepo 'blog' -Workspace 'C:\w' -RepoNames @('blog')).Value | Should -Be 'C:\w\blog'
        Resolve-DefaultRepoItem -DefaultRepo '' -Workspace 'C:\w' | Should -BeNullOrEmpty
        { Resolve-DefaultRepoItem -DefaultRepo 'gone' -Workspace 'C:\w' -RepoNames @('blog') } | Should -Throw "*'defaultRepo' is 'gone'*"
    }
}

Describe 'later commands' {
    BeforeAll {
        $script:later = Join-Path $PSScriptRoot '..' 'queue-prompt.ps1'
        $script:ws = Join-Path $TestDrive 'cmd-ws'
        'blog', 'retro-board' | ForEach-Object { New-Item -ItemType Directory (Join-Path $ws "$_\.git") -Force | Out-Null }
        $script:settings = Join-Path $TestDrive 'none.json'   # missing file = defaults
        function Invoke-Later { pwsh -NoProfile -File $later @args -Workspace $ws -Settings $settings 2>&1 }
    }

    It 'queues with later new and finds the repo by part of its name' {
        Invoke-Later new -Repo retro -Prompt 'add zoom' -Permissions ask | Out-Null
        $LASTEXITCODE | Should -Be 0
        $job = Get-Jobs (Join-Path $ws '.prompt-queue') | Select-Object -Last 1
        $job.Meta['repo'] | Should -Be 'retro-board'
        $job.Meta['permissions'] | Should -Be 'ask'
    }

    It 'edits a pending prompt' {
        Invoke-Later edit retro -Prompt 'add zoom and pan' | Out-Null
        $job = Find-Job (Join-Path $ws '.prompt-queue') 'retro'
        (Split-JobBody $job.Body)['Prompt'] | Should -Be 'add zoom and pan'
    }

    It 'claims, starts, and finishes through the agent commands' {
        $path = Invoke-Later claim -Worker session:t -Session t
        $LASTEXITCODE | Should -Be 0
        "$path" | Should -Match 'working'
        Invoke-Later start retro | Out-Null
        Invoke-Later finish retro -Status done -Result 'did it' | Out-Null
        (Find-Job (Join-Path $ws '.prompt-queue') 'retro').Meta['status'] | Should -Be 'done'
    }

    It 'retry resets attempts' {
        Invoke-Later retry retro | Out-Null
        $job = Find-Job (Join-Path $ws '.prompt-queue') 'retro'
        $job.Meta['status'] | Should -Be 'pending'
        $job.Meta['attempts'] | Should -Be '0'
    }

    It 'cancel moves it to cancelled' {
        Invoke-Later cancel retro | Out-Null
        (Find-Job (Join-Path $ws '.prompt-queue') 'retro').Meta['status'] | Should -Be 'cancelled'
    }

    It 'uses defaultRepo and defaultPermissions from settings in later new' {
        $s = Join-Path $TestDrive 'defaults.json'
        '{ "defaultRepo": "blog", "defaultPermissions": "read-only" }' | Set-Content $s
        pwsh -NoProfile -File $later new -Prompt 'from defaults' -Workspace $ws -Settings $s | Out-Null
        $job = Get-Jobs (Join-Path $ws '.prompt-queue') | Where-Object { (Split-JobBody $_.Body)['Prompt'] -eq 'from defaults' }
        $job.Meta['repo'] | Should -Be 'blog'
        $job.Meta['permissions'] | Should -Be 'read-only'
    }

    It 'fails clearly for an unknown id' {
        $out = Invoke-Later show nothing-like-this
        $LASTEXITCODE | Should -Not -Be 0
        "$out" | Should -Match 'No job matches'
    }
}
