# AI Config

> This project holds my AI tooling configuration — settings, skills, agents, and the prompts that go with them <br/>

---

## Table of Contents

- [What's My Purpose?](#whats-my-purpose)
- [How to Use](#how-to-use)
  - [Working Preferences](#working-preferences)
  - [Claude Code](#claude-code)
  - [Copilot](#copilot)
  - [Shared](#shared)
  - [Prompt Queue](#prompt-queue)
- [Technologies](#technologies)
- [Getting Started (Local Setup)](#getting-started-local-setup)
  - [setup.sh](#setupsh)
- [How to Contribute](#how-to-contribute)

---

## What's My Purpose?

This project holds the config that shapes how AI tooling behaves across my projects.

It is scoped to AI tooling

---

## How to Use

---

### Working Preferences

The cross-repo rules: no AI attribution, commit message style, git safety, branch and CI
conventions. Written twice, once per tool, because neither tool reads the other's file:

* `claude/CLAUDE.md` → install to `~/.claude/CLAUDE.md`
* `copilot/copilot-instructions.md` → see [Copilot](#copilot) below for the two install paths

**These two files are mirrors. Change one, change the other.**

Only cross-repo preferences go in them. Per-repo architecture, commands, and code style
belong in that repo's own `.github/copilot-instructions.md`.

---

### Claude Code

Target: `~/.claude/` (`C:\Users\<user>\.claude` on Windows)

* `CLAUDE.md`
  * The working preferences above. Loads in every project once installed at `~/.claude/CLAUDE.md`
* `settings.json`
  * Dark theme, opus model, custom status line, `frontend-design` plugin enabled
* `statusline-command.js`
  * Renders the status line. Referenced by `settings.json` as `node ~/.claude/statusline-command.js`
* `memory/`
  * **Deliberately not in this repo.** Standing instructions that persist across sessions live at
    `~/.claude/projects/<project-slug>/memory/` — one fact per file, indexed by `MEMORY.md`.
    They are kept local because they accumulate project and client specifics that do not belong
    in a public repo
* `skills/`
  * Custom skills — a `SKILL.md` per folder describing a repeatable workflow
  * `apply-all/` — say **apply-all** with an instruction to roll it across every website repo
    listed in the `directory` app. Derives the roster from `directory`'s source rather than a
    hardcoded list, detects which repos the instruction does not fit (React `connect-4`, the
    shelved `enderle-cattle-company`, and so on), and asks what to do about them **before**
    editing anything
* `agents/`
  * Custom subagent definitions, one markdown file each with frontmatter for model and tools. Empty for now
* `commands/`
  * Custom slash commands, one markdown file per command. Empty for now
* `hooks/`
  * Scripts fired on tool events. Wired up through `settings.json`, not by dropping files here
  * `wmux-md.js` — refreshes an open wmux markdown view after an Edit/Write
  * `prompt-queue.js` — `Stop` hook that points an idle session at the [Prompt Queue](#prompt-queue)

Credentials (`.credentials.json`), history, caches, session state, and telemetry are deliberately **not** captured, see `.gitignore`.

---

### Copilot

Copilot has no true global instructions file, so `copilot/copilot-instructions.md` gets
applied one of two ways:

* **Per repo** — paste it at the top of that repo's `.github/copilot-instructions.md`, above
  the repo-specific sections, and add a short `CLAUDE.md` pointing at it. This is the pattern
  already used in `compare-achievements`
* **Globally in VS Code** — point `github.copilot.chat.codeGeneration.instructions` in user
  settings at a local copy

See `copilot/README.md` for both, including the exact settings snippet.

---

### Shared

Tool-agnostic prompt material, `CLAUDE.md` templates and prompt snippets that get copied into individual project repos rather than into a global config directory.

---

### Prompt Queue

Queue prompts while out of tokens, work them once tokens are back. Tool-agnostic — anything
that can read files can work the queue.

* `prompt-queue/queue-prompt.ps1`
  * Walks through: attach a repo (`none`, recent repos, then every git repo in the workspace,
    type to filter) → permissions (`allow-all` default, `ask`, `read-only`) → prompt (blank line
    or Tab to finish) → confirm (must type `y`, `yes`, `n`, or `no`; blank re-asks)
  * Full-screen and redrawn in place, so nothing piles up in scrollback; only the final
    `Queued:` line is left behind
  * `Tab` / `Enter` moves forward a step, `Shift+Tab` goes back with earlier picks kept, `Esc`
    quits without queuing
  * Works from `C:\workspace` unless settings say otherwise; `-Workspace <path>` overrides both
  * Writes one markdown file per prompt to `<workspace>\.prompt-queue\pending\`
  * Remembers repos it queued for in `<workspace>\.prompt-queue\.recent-repos.json` and pins
    the most recent at the top of the repo list
* `prompt-queue/later.settings.example.json`
  * Template for personal settings, see [Settings](#later-settings) below
* `prompt-queue/queue-jobs.ps1`
  * Shared job helpers (read/write job files, claim, status changes) used by `later` and the runner
* `prompt-queue/agent-instructions.md`
  * How an agent works the queue: claim, start, finish through `later` commands so every change
    is recorded the same way. Copied to `.prompt-queue\README.md` on every run, so edit it here

<a id="managing-jobs"></a>
**Managing jobs** — each queued prompt is a job with a status, a worker, and a history:

| Status | Folder | Meaning |
|---|---|---|
| `pending` | `pending/` | Waiting |
| `picked-up` | `working/` | Claimed by a worker, not started yet |
| `running` | `working/` | Agent is working it |
| `needs-input` | `waiting/` | Stopped on a question - `later answer <id> "..."` resumes the same session |
| `done` | `done/` | Finished, `## Result` has the summary |
| `failed` | `failed/` | Could not finish, `## Result` says why |
| `cancelled` | `cancelled/` | Cancelled with `later cancel` |

Each job file records `worker` (`session:<id>` for an interactive Claude session,
`runner:<pc>:<pid>` for the scheduled runner), `session` (the Claude session id), `pid`,
`attempts`, `picked_up` / `started` / `finished`, and `log`, plus a `## History` line for every
change. `later list` shows `stale` for a runner job whose process is gone.

```powershell
later                       # queue a prompt (walkthrough)
later new -Prompt "..." [-Repo <name>] [-Permissions allow-all|ask|read-only]
                            # queue in one line. -Repo: none (default), a name, or a unique part of one
later edit <id> [-Prompt "..."]   # change a pending prompt; no -Prompt opens $env:EDITOR (else VS Code, else Notepad)
later list [-All]           # status, age, worker, prompt. -All includes finished jobs older than 3 days
later watch [-All]          # live list, refreshed every 2s - q / Esc quits. Handy in a side pane
later show <id>             # details, prompt, history, result, tail of the output
later log <id> [-Follow]    # full output of a headless run; -Follow streams it while it runs
later resume <id>           # open the job's Claude session to read or continue the conversation
later retry <id>            # failed / done / cancelled / stale job back to pending
later cancel <id>           # cancel a pending or running job (stops a headless run)
later answer <id> "text"    # answer a needs-input job; the next run resumes its session with it
later help
```

`<id>` is any unique part of the id — `later show retro` or `later log 131736`.

Agents use `later claim -Worker <name> [-Session <id>]`, `later start <id>`, and
`later finish <id> -Status done|failed -Result "..."`; see `agent-instructions.md`.

Setup is one alias, `later`, already in the `scripts` repo's PowerShell profile and `.bashrc`:

```powershell
function Invoke-QueuePrompt { & "C:\workspace\ai-config\prompt-queue\queue-prompt.ps1" @args }
Set-Alias later Invoke-QueuePrompt
```

**Claude picks it up on its own.** `claude/hooks/prompt-queue.js` runs as a `Stop` hook — every
time a session ends a turn with prompts pending, it tells Claude to work the queue. That covers a
wmux-resumed session too: once tokens are back and its own work is finished, it moves on to the queue.

* Unfinished work in the session, or waiting on you for an answer → Claude stops anyway; the
  queue is offered again at the next turn end
* One session works the queue at a time (`.prompt-queue\.worker.json`, stale after 30 min).
  Each prompt is claimed by moving it to `working/`
* `PROMPT_QUEUE_DIR` overrides the queue location

**The hook needs an open session.** If nothing is running when tokens come back, nothing ends a
turn and the queue sits. The scheduled runner covers that gap.

<a id="queue-runner"></a>
**Scheduled runner** — `prompt-queue/run-queue.ps1`, dev PCs only:

* Runs every 30 minutes as the Windows scheduled task `prompt-queue-runner` (current user, only
  while logged on, catches up after sleep)
* Nothing waiting → exits at once, no Claude call, no tokens
* Prompts waiting and no other worker (fresh `.worker.json`, or a file in `working/` touched in
  the last 30 min) → works them one at a time, oldest first. Each job gets its own
  `claude -p` run in the job's `path`, with `--permission-mode auto` and a fresh session id
* Per job it records worker, session, pid, and timestamps, writes the output to
  `.prompt-queue\logs\<id>.log`, and puts the agent's final summary in `## Result`. The agent
  ends with `QUEUE-STATUS: done|failed`; with no marker, exit code decides
* Still out of tokens → the job goes back to `pending` (history says `deferred`) and the runner
  stops. If the limit message gives a reset time (`|<epoch>`, `resets 3pm`, `resets in 2h 15m`)
  it is saved to `.prompt-queue\.limit.json`, polls skip without starting Claude until then, and
  a one-off task `prompt-queue-runner-reset` runs the queue 2 min after the reset. `later list`
  shows `out of tokens until ...`. No reset time found → the next poll retries
* Headless can't ask mid-run, so a job that needs an answer stops as `needs-input` with the
  question in `## Result`. `ask` jobs investigate, then stop there before changing anything.
  `later answer <id> "..."` sends it back to pending and the next run resumes the same Claude
  session with the answer (`claude -p --resume`)
* Runs use `--output-format json`, so each job also records `cost` (USD), `duration` (seconds),
  `turns`, `tokens_in`, `tokens_out` - summed across resumed runs. `later show` prints them,
  `later list` totals the cost of the jobs it lists, and the raw JSON is kept as
  `logs\<id>.json`. The output text lands in the log when a run ends, so `later log -Follow`
  shows each run as it finishes, not token by token
* Each run first reaps stale jobs: back to `pending` while `attempts` < `maxAttempts`, else
  `failed` with a note. `later retry` resets `attempts` to 0. Both limits are in
  [Settings](#later-settings)
* Never commits or pushes. Commits wait for you
* Runner activity (skips, starts, outcomes) goes to `C:\workspace\.prompt-queue\runner.log`

Setup:

* **New dev PC** — automatic. `scripts/Setup-NewPC.ps1` schedules it when DevTools and AI hooks
  are on (the default), once Claude Code and PowerShell 7 are installed. If either was missing,
  install it and re-run the setup script
* **Home, media, or business PC** — not wanted. Run setup with `-IncludeDevTools:$false` (or
  just `-IncludeQueueRunner:$false`) and it is left out
* **By hand**:

```powershell
pwsh C:\workspace\ai-config\prompt-queue\run-queue.ps1 -Install     # schedule every 30 min
pwsh C:\workspace\ai-config\prompt-queue\run-queue.ps1              # run once now
pwsh C:\workspace\ai-config\prompt-queue\run-queue.ps1 -Uninstall   # remove the schedule
Get-ScheduledTaskInfo prompt-queue-runner                            # last/next run
```

`-Install` also takes `-EveryMinutes <n>`, `-Workspace <path>`, and `-PermissionMode <mode>`
(any `claude --permission-mode` value; `auto` is the default). Re-run `-Install` to change them.

**Tests** — Pester 5 specs in `prompt-queue/tests/` cover the job library (file format, claiming,
answers, limits, usage, reaper, settings) and the `later` commands. CI runs them on every push and
PR to `master` (`.github/workflows/test.yml`). Locally:

```powershell
Install-Module Pester -MinimumVersion 5.5 -Scope CurrentUser   # once; Windows ships 3.4
Invoke-Pester prompt-queue/tests
```

**Copilot has no hooks** — tell it: `work the queue in C:\workspace\.prompt-queue`.

`permissions` is an instruction the agent reads, not enforcement — it cannot lift or tighten
the permissions the agent session itself was started with.

<a id="later-settings"></a>
**Settings** — personal options for `later`, kept out of git:

```powershell
Copy-Item prompt-queue\later.settings.example.json prompt-queue\later.settings.json
```

Edit `prompt-queue/later.settings.json` (gitignored). Every option is optional; leave one out to
get its default. A missing file means all defaults. `-Settings <path>` points at a different file.
Keys starting with `_` are ignored, so `_comment` notes are fine; unknown keys print a warning.
A bad value stops the script with a message naming the setting.

Every step can take a default; `skipRepo` / `skipPermissions` drop that step from the walkthrough
and use the default. Skipped steps show in parentheses in the step trail, and the pick is marked
`(default)`. Example - always queue for `retro-board` with `ask`, straight to the prompt:

```json
{ "defaultRepo": "retro-board", "skipRepo": true, "defaultPermissions": "ask", "skipPermissions": true }
```

| Option | Default | What it does |
|---|---|---|
| `workspace` | `C:\workspace` | Folder whose subfolders are offered as repos, and where `.prompt-queue` lives. Environment variables like `%USERPROFILE%` expand. `-Workspace` overrides it |
| `include` | `[]` | Only list repos matching one of these names. Wildcards ok (`retro-*`). Empty means all |
| `exclude` | `[]` | Hide repos matching any of these names. Wildcards ok. Applied after `include` |
| `requireGit` | `true` | Only list folders that contain `.git`. `false` lists every folder (dot-folders stay hidden) |
| `showNone` | `true` | Offer `none` (work from the workspace root) at the top of the repo list |
| `recentCount` | `3` | How many recently queued repos to pin under `none`. `0` turns recents off |
| `defaultRepo` | `""` | Repo pre-selected on the repo step: a folder name or `none`. Empty means nothing pre-selected. Also what `later new` uses without `-Repo` |
| `skipRepo` | `false` | Skip the repo step and use `defaultRepo`. Needs `defaultRepo` set, or the script stops with an error |
| `defaultPermissions` | `allow-all` | Pre-selected choice on the permissions step: `allow-all`, `ask`, or `read-only`. Also what `later new` uses without `-Permissions` |
| `skipPermissions` | `false` | Skip the permissions step and use `defaultPermissions` |
| `maxListRows` | `0` | Cap on repo rows shown at once. `0` fits the terminal height |
| `maxAttempts` | `3` | Runner: how many times a job that keeps going stale is requeued before it is marked `failed`. Out-of-tokens deferrals don't count |
| `staleHours` | `4` | Runner: a job in `working/` is stale when its runner process is gone, or (any other worker) its file hasn't changed for this many hours |
| `command` | `claude -p` | Runner: the command line that starts your agent, e.g. `copilot -p --allow-all-tools`. The prompt goes in on stdin. For `claude`, the runner also adds a session id (so `later resume` and `later answer` pick up the same conversation), `--permission-mode`, and JSON output for cost and tokens. Any other agent gets plain-text output, and an answered job runs again from the start with the earlier result and the answer added |

---

## Technologies

- Claude Code
- Markdown
- Javascript
- PowerShell

---

## Getting Started (Local Setup)

* Install [Claude Code](https://claude.com/claude-code)
* Clone [repo](https://github.com/rbrock44/ai-config)
* Run `./setup.sh`
* Restart Claude Code

---

### setup.sh

Sets up **both tools**. Safe to run repeatedly — it is the update path as well as the install
path, so on a second machine it is `git pull && ./setup.sh`.

| Tool | What it does |
| --- | --- |
| Claude Code | copies `claude/` into `~/.claude/` |
| Copilot | points VS Code user settings at `copilot/copilot-instructions.md` |

```bash
./setup.sh              # install or update both
./setup.sh --pull       # capture Claude changes made on this machine back into the repo
./setup.sh --claude     # Claude Code only
./setup.sh --copilot    # Copilot only
./setup.sh --dry-run    # show what would change, touch nothing
./setup.sh --help
```

What it does and does not do:

* Files that already match are reported `unchanged` and left alone — no needless rewrites
* A file that differs is **backed up before being overwritten**, into
  `~/.claude/backups/ai-config-sync/<timestamp>/`
* Only the managed set is touched: `CLAUDE.md`, `settings.json`, `statusline-command.js`, and
  the `skills/`, `agents/`, `commands/`, `hooks/` trees. Everything else in `~/.claude` —
  credentials, history, sessions, caches, plugins — is never read or written
* It never deletes on the far side. Removing a skill from the repo will not remove it from
  `~/.claude`; delete that by hand
* `memory/` is never synced in either direction, by design
* `settings.json` is written by Claude Code itself, so overwriting it can drop machine state.
  The script warns specifically when that file was the one replaced, and points at the backup

`--pull` is the reverse direction, for when a skill or setting was edited on the machine
rather than in the repo. Review with `git diff` before committing. It is Claude-only —
there is nothing to pull back out of VS Code settings.

`CLAUDE_HOME` overrides the target if `~/.claude` is not where the config lives.

**On the Copilot half:** it writes two keys into VS Code user settings —
`github.copilot.chat.codeGeneration.instructions` and
`...commitMessageGeneration.instructions` — both pointing at this repo's file, using an
absolute path derived at runtime so each machine gets its own. Existing settings are preserved
and the file is backed up first. If the settings file has comments or a trailing comma it is
not valid JSON, so the script refuses to touch it and tells you rather than risking your
config. This covers Copilot Chat in VS Code only — not github.com and not other editors, which
still need the per-repo `.github/copilot-instructions.md`. See `copilot/README.md`.

---

## How to Contribute

Found a typo or a small, obvious fix? Open a PR directly.
Want to change behavior or add something bigger? Open an issue first so we can talk it through before you put in the work.

---
