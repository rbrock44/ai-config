# AI Config

Configuration repo for AI tooling — Claude Code settings, custom skills/agents/commands, and
the cross-repo working preferences both Claude and Copilot follow. No build, no tests, no
deploy; everything here is config and markdown that gets copied to a target location.

## Layout

- `claude/CLAUDE.md` — cross-repo working preferences, installed to `~/.claude/CLAUDE.md` so
  they load in every project
- `copilot/copilot-instructions.md` — the same preferences phrased for Copilot; see
  `copilot/README.md` for the two ways to install it
- `claude/settings.json`, `claude/statusline-command.js` — copied to `~/.claude/`
- `claude/{skills,agents,commands,hooks}/` — custom Claude Code extensions, empty for now
- `shared/` — tool-agnostic prompt material copied into individual project repos
- `prompt-queue/` — `queue-prompt.ps1` queues prompts to work later; `agent-instructions.md`
  is copied into the queue folder and tells any agent how to work it. Run via the `later`
  alias defined in the `scripts` repo's shell profiles. `claude/hooks/prompt-queue.js` is the
  `Stop` hook that sends an idle Claude session to the queue. Personal `later` options go in
  `prompt-queue/later.settings.json` (gitignored), copied from `later.settings.example.json`

## Conventions

- **`claude/CLAUDE.md` and `copilot/copilot-instructions.md` are mirrors.** They state the
  same rules in tool-appropriate wording. Editing one without the other is a bug — the whole
  point is that both tools behave the same way
- Preference files make claims backed by counts measured from the actual repos ("18 of 21
  workflows", "87% start lowercase"). If a claim is updated, re-measure rather than estimating
- Only cross-repo preferences belong in those two files. Per-repo architecture, commands, and
  code style go in that repo's own `.github/copilot-instructions.md`
- `memory/` is deliberately absent and gitignored — it accumulates project and client
  specifics that do not belong in a public repo
- Nothing machine-specific gets committed: no absolute install paths, no credentials, no
  session or cache state. See `.gitignore`
