# Prompt Queue

Prompts queued with `queue-prompt.ps1` while out of tokens. Work through them.

This file is copied here from `ai-config/prompt-queue/agent-instructions.md` every time a
prompt is queued. Edit it there, not here.

## Layout

* `pending/` - waiting to be worked, one `.md` file per prompt
* `done/` - finished
* `failed/` - attempted, could not finish

## Each file

Frontmatter, then the prompt as the body:

* `repo` - folder name under the workspace, or `none`
* `path` - directory to work in
* `permissions` - `allow-all`, `ask`, or `read-only`
* `created` - when it was queued

## How to work the queue

1. Take files in `pending/` oldest first (filenames sort by time)
2. Work in `path`. Follow that repo's own instructions file
3. Respect `permissions`:
   * `allow-all` - act without asking
   * `ask` - confirm before edits, commands, or anything outward-facing
   * `read-only` - investigate and report only, change nothing
4. When finished, append a `## Result` section with a short summary, set `status: done`,
   and move the file to `done/`
5. If blocked, append `## Result` with what is blocking, set `status: failed`, move it to
   `failed/`, and continue with the next prompt
6. Normal git rules still apply - queued prompts never grant approval to commit or push
