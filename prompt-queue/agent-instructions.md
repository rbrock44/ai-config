# Prompt Queue

Jobs queued with `later` (`queue-prompt.ps1`) while out of tokens. Work through them.

This file is copied here from `ai-config/prompt-queue/agent-instructions.md` every time a
prompt is queued. Edit it there, not here.

## Layout

* `pending/` - waiting to be worked, one `.md` file per job
* `working/` - claimed (`picked-up`) or in progress (`running`)
* `waiting/` - stopped on a question (`needs-input`), waiting for `later answer`
* `done/` - finished
* `failed/` - attempted, could not finish
* `cancelled/` - cancelled by the user
* `logs/` - output of headless runs, one `<id>.log` per job

## Each file

Frontmatter, then the prompt, then `## History` (every status change) and `## Result`:

* `id` - the filename without `.md`
* `repo` / `path` - folder name under the workspace (or `none`) and the directory to work in
* `permissions` - `allow-all`, `ask`, or `read-only`
* `status` - `pending`, `picked-up`, `running`, `needs-input`, `done`, `failed`, `cancelled`
* `worker` - who has it: `session:<claude session id>`, `runner:<pc>:<pid>`, or a name you pick
* `session` - Claude session id, so the user can `later resume <id>` to read the conversation
* `pid`, `attempts`, `created`, `picked_up`, `started`, `finished`, `log`

Do not hand-edit status fields or move files. Use the commands below so every change is
recorded the same way.

## How to work the queue

`later` here means:

```
pwsh -NoProfile -File {{LATER}}
```

1. Claim the oldest pending job. It prints the claimed file's path, or `Nothing pending.`
   (exit 1) when the queue is empty:
   `later claim -Worker session:<your session id> -Session <your session id>`
   No session id (Copilot, other tools)? Use `-Worker copilot` or similar and skip `-Session`
2. Read the file. Mark it running: `later start <id>`
3. Work in `path`. Follow that repo's own instructions file
4. Respect `permissions`:
   * `allow-all` - act without asking
   * `ask` - confirm before edits, commands, or anything outward-facing
   * `read-only` - investigate and report only, change nothing
5. Finish it:
   `later finish <id> -Status done -Result "what changed, files touched, tests run, suggested commit message"`
   Need an answer or approval and the user isn't here? `-Status needs-input` with the question
   in `-Result`; the user replies with `later answer <id> "..."` and the job resumes in your
   session. Blocked for good? `-Status failed` with what is blocking. Then claim the next job
6. Normal git rules still apply - queued prompts never grant approval to commit or push
