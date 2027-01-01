# apple-tasks (CLI)

> **Product 1 of 2** in this monorepo — the agent-facing API.
> See [../docs/architecture.md](../docs/architecture.md) for how this relates to
> the [AgentTasks](../apps/AgentTasks) ops/Siri app, and [../mcp/](../mcp/) for
> the MCP wrapper.

Apple Reminders as an agent task queue. This Swift CLI (EventKit) is the backbone;
the MCP server in `../mcp` exposes the same surface to agents. Plans and tasks stay
fully visible in the Reminders app on Mac, iPhone, and watch.

## Conventions

- **A plan = a Reminders list. A task = a reminder in it.**
- **Calendar events use the same `[tag]` convention**, so agents can tag time blocks.
- **Tags are `[tag]` prefixes on the title**: `[Claude][repo2] Add MFA to sign in page`.
  Only *leading* bracket groups count as tags; tags can't contain spaces or brackets.
  The CLI/MCP always parses them out, so consumers see
  `{"title": "Add MFA to sign in page", "tags": ["Claude", "repo2"], ...}`.

This convention exists because EventKit exposes neither native Reminders `#tags`
nor subtask relationships — title prefixes and lists are the portable equivalents.

## Build

```bash
# from repo root:
make            # builds the CLI and the optional native-tags helper
# binaries: cli/.build/release/apple-tasks, cli/.build/release/apple-tasks-private
make install    # signs + copies both to ~/.local/bin (override BINDIR= or PREFIX=)

# or from this directory:
make cli && make helper
swift build -c release   # CLI only; everything works without the helper
```

`cli/.build/` is a build directory, not a deploy target. launchd, the app and
the Mail rule run `~/.local/bin/apple-tasks`, which only changes when you run
`make install` (or `make install-agent` / `make app`, which run it). The
helper is installed next to the binary because `NativeTags` looks for
`apple-tasks-private` beside the resolved executable. `make cli` links the
git commit into the binary (`__TEXT,__at_build`, generated under `.build/`,
so the tracked tree stays clean):

```bash
apple-tasks --version   # 0.1.0 (commit 1a2b3c4d5e6f), or "-dirty" / "unknown"
```

A plain `swift build` / `swift test` (as in CI) has no stamp and reports
`unknown`.

### Native tag mirroring

When tags are written (`add -t`, `update --add-tag`), the CLI also mirrors them
to **real Reminders tags** via `apple-tasks-private`, a small helper that uses
Apple's private ReminderKit framework (see `docs/remctl-spike.md`). The `[tag]`
title prefix remains the source of truth — the mirror is idempotent and
best-effort:

- Output gains `"nativeTags": true|false` on add/update (omitted if no tags).
- A failed mirror warns on stderr but never fails the command.
- A name already present natively is skipped, never duplicated (compared in
  Reminders' stored form: `dispatched:mbp` is stored as `dispatchedmbp`).
- Removal follows the title: `update --remove-tag`, shedding a claim tag on
  finish, and the recurrence roll in `complete` all remove the matching
  native hashtag too (`REMReminderHashtagContextChangeItem.removeHashtag:`).
- `remirror-tags [--dry-run] [--id …] [--list …]` reconciles: adds missing
  hashtags, drops duplicates, and prunes stale `#dispatched…`/`#failed…`
  chips the title no longer carries. It never removes other native tags.
  Before 2026-09-07 the mirror was additive and blind, so every dispatch
  pass on a recurring task appended another copy — run `remirror-tags`
  once to clean up.
- `--no-native-tags` skips the mirror; deleting the helper binary disables it
  globally. `APPLE_TASKS_PRIVATE_BIN` overrides the helper path.
- Private API caveat: may break on any macOS update (the helper probes every
  class/selector and fails gracefully). Verified working on macOS 27.0 beta.

First run prompts for Reminders access (macOS 14+ "full access"), attributed to the
terminal/app that launched it. Grant in System Settings > Privacy & Security > Reminders.

The same helper also nests reminders as **native subtasks**: `apple-tasks
update <child> --parent <parent>` (and MCP `task_update` `parent`) makes one
task a subtask of another — so a plan list can show agent work as parent +
steps instead of a flat pile. `"subtask": true|false` appears in the output;
`doctor`'s private-helper `--check` reports `"subtasks": true` when the API is
present. Note: a subtask op changes the reminder's *local* id (the sync-stable
`externalId` is unaffected — prefer it for follow-up calls). Detaching a
subtask is intentionally not exposed: ReminderKit's `removeFromParentReminder`
leaves the reminder un-filed and thus invisible to EventKit (roadmap #26).
Sections aren't mirrored yet (the reminder→section reference is unproven).

## CLI

```bash
apple-tasks lists                                  # show lists (plans)
apple-tasks lists add "repo2-plan"                 # create a list
apple-tasks add --list "Code Tasks" -t claude -t repo2 \
    --due 2026-06-10 --priority high "Add MFA to sign in page"
apple-tasks list --list "Code Tasks" -t claude     # open tasks tagged claude
apple-tasks list --status all                      # everything, everywhere
apple-tasks list --overdue                         # due date has passed
apple-tasks list --due-before 2026-07-12           # due before then (whole day incl.)
apple-tasks update <id> --add-tag backend --remove-tag repo2 --title "New title"
apple-tasks update <child-id> --parent <parent-id>   # native subtask (private helper)
apple-tasks complete <id>
apple-tasks uncomplete <id>
apple-tasks delete <id>
apple-tasks show <id>
```

All output is compact JSON. Errors go to stderr with exit code ≠ 0.
Task ids accept either the local or sync-stable external identifier.

### Calendar events

Calendar access is a separate macOS permission from Reminders (granted the same way).

```bash
apple-tasks calendars                              # list calendars (+ writable flag)
apple-tasks events list                            # today through +7 days
apple-tasks events list --from 2026-06-11 --to 2026-06-12 -t claude
apple-tasks events add --calendar Home -t claude -t repo2 \
    --start "2026-06-11 09:00" --duration 90 "Deep work: MFA implementation"
apple-tasks events add --start 2026-06-12 "Release day"   # date-only start = all-day
apple-tasks events update <id> --start "2026-06-11 13:00" --end "2026-06-11 14:30"
apple-tasks events delete <id>
```

### Notes & Mail (read-only, via Apple Events)

Notes and Mail have no public framework; these shell out to JXA. First use may
prompt for Automation permission ("Terminal wants to control Notes/Mail").

```bash
apple-tasks notes scan                       # notes modified since last scan
                                             # (watermark in ~/.config/apple-tasks/state.json;
                                             #  first run looks back 24h)
apple-tasks notes scan --since 2026-06-01 --folder Work --max-chars 500   # stateless
apple-tasks mail scan --since 2026-06-02 --limit 20    # inbox headers, newest first
apple-tasks mail show <id> --max-chars 2000            # one message with body
```

Bodies come back as plain text (HTML stripped). Password-protected notes are
invisible to scripting. `mail scan` returns `[]` unless Mail.app is actually
syncing the account.

AgentTasks also adopts the Notes App Intents domain (macOS 27,
`NotesSchemaIntents.swift`): *"Hey Siri, create a note in AgentTasks"*
shells to `notes create` under the hood. Calendar/mail domain adoption was
attempted and descoped — see [roadmap #29](../docs/roadmap.md) for the reasons why.

### Contacts (read-only, always)

CNContactStore is public API — no JXA needed, but it's a separate Contacts
TCC prompt per host process (`doctor` reports it).

```bash
apple-tasks contacts search sarah            # by name → id, emails, phones, birthday, addresses
apple-tasks contacts search sarah@corp.com   # '@' in the query switches to email match
apple-tasks contacts show <id>
```

Agents never edit the address book — there is deliberately no write path.

## MCP server

See [`../mcp/README.md`](../mcp/README.md) for install and the full tool list.
Summary of tools (35):

- Tasks: `task_list`, `task_show`, `task_create`, `task_update`,
  `task_complete`, `task_uncomplete`, `task_delete`
- Plans: `plan_list`, `plan_create`
- Events: `event_list`, `event_create`, `event_update`, `event_delete`, `calendar_list`
- Notes/Mail: `notes_scan`, `mail_scan`, `mail_show` (read-only),
  `note_create` (NEW notes only — existing notes are never edited)
- Capture channels: `screenshots_scan` (on-device Vision OCR of an image
  folder), `files_scan` (text/markdown dropped in an iCloud inbox folder,
  optional archive) — both watermarked; feed the text to triage
- Contacts (read-only, always): `contact_search` (by name, or by email when
  the query contains `@`), `contact_show` — resolve WHICH Sarah a task means,
  rank known senders in mail triage; separate Contacts TCC prompt, `doctor`
  reports the grant
- Bridges: `shortcut_list`, `shortcut_run` (escape hatch to HomeKit/Focus/anything
  Shortcuts can do), `notify` (banner; `push: true` also sends via ntfy so it
  reaches your phone — config `~/.config/apple-tasks/notify.json`:
  `{"ntfy": {"topic": "your-topic"}}`, optional `"server"`; never commit it)
- Dispatcher ops: `dispatch_run` (dry-run by default; refuses recursive
  dispatch from agent-spawned sessions), `dispatch_list`, `run_log` — a
  supervisor agent can reap, retry, and read failure logs over MCP
- Location: `whereami` (this Mac), `findmy_devices` / `findmy_locate` (AirTags
  via the FindMy.py sidecar — see below)
- Triage: `triage_inbox` (one-shot classify + route untagged inbox items; dry-run by default)
- Digest: `digest` (agent activity + dispatch outcomes + due today + today's
  calendar as one JSON blob; `note: true` writes it as an Apple Note,
  `push: true` sends a one-line ntfy summary)
- Introspection: `audit_log`, `doctor`

The CLI mirrors the push path as `apple-tasks notify <title> <message>
[--push]`; the dispatcher pushes failures/timeouts automatically when
notify.json is configured (banners follow `notifyOn`).

The server shells out to the Swift binary at `cli/.build/release/apple-tasks`
(the checkout it runs from, which suits agents working on this repo).
Override with the `APPLE_TASKS_BIN` env var, for example
`APPLE_TASKS_BIN=~/.local/bin/apple-tasks` to use the `make install` copy that
launchd runs. The HTTP bridge (`server/`) and AgentTasks.app look for
`~/.local/bin/apple-tasks` before falling back to the build directory.

### Location: whereami & Find My sidecar

`apple-tasks whereami` (+ MCP `whereami`) returns a one-shot CoreLocation fix
for this Mac with a reverse-geocoded place name. First use triggers a Location
Services TCC prompt; like Reminders, the grant is **per host process** (grant
Terminal ≠ grant your MCP host) — `doctor` reports the status. Agents can use
it for "am I home?" checks, location-aware triage, and geotagging digests.

Real Find My data (AirTags etc.) has no public API, so it ships as an
**optional sidecar** built on [FindMy.py](https://github.com/malmeloo/FindMy.py).
Setup (one-time):

```bash
python3 -m venv ~/.config/apple-tasks/findmy/venv
~/.config/apple-tasks/findmy/venv/bin/pip install -r ../tools/findmy/requirements.txt   # pinned FindMy.py
~/.config/apple-tasks/findmy/venv/bin/python3 ../tools/findmy/findmy-sidecar.py login   # Apple ID + 2FA
# then drop AirTag pairing .plist / accessory .json files into
# ~/.config/apple-tasks/findmy/accessories/ (see FindMy.py docs for export)
```

The MCP server auto-detects that venv (override with
`APPLE_TASKS_FINDMY_PYTHON`). Session tokens are stored at
`~/.config/apple-tasks/findmy/account.json` (mode 600) — treat that file like
a password. **Caveats:** FindMy.py reverse-engineers Apple's Find My network;
it is read-only against your own account, but it is not a sanctioned API and
may break with Apple changes. Use a dedicated Apple ID if you're uncomfortable
attaching your main one. The `login` step is interactive by design and is
refused when invoked non-interactively (e.g. by an agent).

### Notes-to-tasks triage loop

> /loop 1h Call notes_scan() (the watermark advances automatically). For each
> returned note, extract action items: things with a date/time become calendar
> events (event_create), actionable work becomes tagged tasks (task_create,
> list "Code Tasks" or the right plan). Put the source note's name in the
> created item's notes field. Ignore journal-style content; when unsure, skip —
> never create duplicates of items you created in a previous iteration.

## Agent routing pattern

Give an agent a standing instruction like:

> Query `task_list(tags: ["claude"])`, pick up open tasks, do the work,
> then `task_complete(id)`.

Tag tasks with the agent (`[claude]`, `[codex]`), the repo (`[repo2]`), or the
model to run with (`[opus]`) — any combination, filtered with AND semantics.

## Dispatcher & audit log

Every mutation is recorded to `~/.config/apple-tasks/apple-tasks.db` with
timestamp and caller (`mcp`, `agent:<tag>`, or the parent process). Inspect
with `apple-tasks log` / `apple-tasks dispatches`, or the `audit_log` MCP tool.

`apple-tasks dispatch` finds open tasks tagged `[auto]`, marks them
`[dispatched]`, and launches an agent with a prompt containing the task
details and self-complete instructions. A leading tag that matches an
`agents.json` lane (`[cursor]`, `[hermes]`, …) **pins** that provider.
`[auto]` with no lane tag walks `modelPrefs.auto` and takes the first
**available** worker (command/llm present, under `maxConcurrent`, gates
pass; `worktree: true` lanes need a workdir tag). Classifier/ops lanes
(`triage`, `local`, `jev`, `doctor`, `heal`) and lanes with `"auto": false`
are never in the auto pool. If nothing is
available the task stays queued — it is not `[failed]`. Config at
`~/.config/apple-tasks/agents.json`:

```json
{
  "agents": {
    "claude": {
      "description": "Coding agent, alternative to cursor for repo work",
      "command": ["claude", "-p", "{prompt}", "--permission-mode", "acceptEdits"],
      "worktree": true,
      "timeoutMinutes": 60,
      "maxConcurrent": 1,
      "envPassthrough": ["ANTHROPIC_API_KEY"],
      "conditions": { "location": "home", "power": "ac", "maxLoad": 8 }
    }
  },
  "envMode": "scrubSecrets",
  "places": { "home": { "lat": 30.46, "lon": -97.63, "radiusM": 200 } },
  "triage": { "agent": "triage", "inbox": "Reminders" },
  "jev": { "apiKeyEnv": "TYPESAFE_API_KEY", "applyConfidence": 0.7, "reviewConfidence": 0.45 },
  "workdirs": { "repo2": "~/Code/repo2" },
  "repoDescriptions": { "repo2": "Second checkout; personal/side-project work" },
  "requireAutoTag": true,
  "maxRetries": 2,
  "retryBackoffMinutes": 30,
  "maxConcurrent": 2,
  "keepFailedWorktreeDays": 7,
  "pendingReviewWorktreeDays": 0,
  "retention": { "runLogDays": 30, "failedRunLogDays": 90, "ledgerTextDays": 180 },
  "limits": { "maxPerDay": 40, "maxAutomatedPerDay": 10, "maxPerLanePerDay": { "claude": 15 } },
  "notifyOn": "failure",
  "modelPrefs": { "auto": ["hermes", "cursor", "claude", "antigravity"] },
  "autoBudget": "skipRed"
}
```

`pendingReviewWorktreeDays` defaults to off (`0` or omitted). Set it to a
positive number of days (14 is a reasonable start) to have GC delete only
the worktree directory of an unmerged succeeded run and keep the git branch.

`retention` (#70) bounds what dispatch keeps. Each live pass's GC step deletes
the run log and prompt copy (`runs/<id>.log`, `runs/<id>.prompt`) of a
succeeded or cancelled run after `runLogDays` (default 30), and of a failed,
timed-out or aborted run after `failedRunLogDays` (default 90). Runs that
still have a worktree, such as an unmerged branch pending review, keep their
log. After `ledgerTextDays` (default 180), agent summaries, audit details and
answered approval questions are cleared. The ledger rows themselves stay, so
retry accounting and history still work. The ledger is checkpointed and
`VACUUM`ed at most once a day. `0` keeps that item forever. `doctor` reports
the windows, the size of `runs/` and the ledger, and the oldest retained log.

`limits` (#68) caps claims per local day: `maxPerDay` across lanes,
`maxPerLanePerDay` per lane, and `maxAutomatedPerDay` for tasks a human
did not create. Each ledger row records an `origin`, taken from the audit row
that created the task: `doctor` (heals), `github` (`sync-github`), `mcp` or
`agent:<tag>`. Everything else counts as `human`, including tasks made in
Reminders, Siri or mail rules, and `proposals accept`. A reached cap leaves
tasks queued (`gated: daily … limit reached`) until midnight, sends one
"Needs you" push per cap per day, and shows in `doctor` (`limits`) and the
digest. Absent or `0` means no cap. `maxConcurrent` still bounds parallel runs.

`apple-tasks stop --all [--reason …]` is the kill switch. It pauses claiming
indefinitely, cancels every running dispatch (process groups, claims shed,
no `[failed]`), and turns off `research run`, `doctor --enqueue-heals` and
its playbooks. `dispatch-resume` undoes it. Dispatched agents are refused
both. It is also available as MCP `dispatch_stop`, HTTP `POST /v1/stop` (no
resume route) and **Stop all** in the menu bar (click twice).

The first task tag matching a `workdirs` key sets the agent's working
directory. Optional `repoDescriptions` (same keys) is the text Jev sees
as the repo Choice criteria; without it Jev falls back to the workdir
path and rarely clears `applyConfidence` on repo. A task with no matching
tag is not an error: it runs in a throwaway per-dispatch scratch directory
(`~/.config/apple-tasks/scratch/<id>`) — the right shape for research,
calendar debriefs, and notify-me tasks whose deliverable is a note or a
notification, not code. Dedupe is enforced by both the dispatch ledger
and the `[dispatched]`/`[failed]` tags. Always test routing with
`apple-tasks dispatch --dry-run` first.

Starter config (includes **cursor**, **hermes**, **doctor**, **heal**, claude, copilot, antigravity, conductor, triage):
[`examples/agents.json`](../examples/agents.json).

### Supported agent CLIs

Any argv template works; these are the lanes the example config ships:

| Tag | Binary | Notes |
|-----|--------|--------|
| `cursor` | [`agent`](https://cursor.com/docs/cli/overview) (Cursor Agent CLI) | `-p --force --trust --approve-mcps --sandbox disabled`. Auth: `agent login` or `CURSOR_API_KEY`. Install puts the binary in `~/.local/bin` (not on the default GUI/launchd PATH) — the dispatcher prepends that dir automatically. |
| `hermes` | [`hermes`](https://github.com/nousresearch/hermes-agent) | House lane: `hermes -z` pinned to the local `ollama-launch` provider + Home Assistant toolset. `worktree: false` (no git). Tag `[hermes][auto]`. |
| `doctor` | `agent` (same CLI as cursor) | Home Doctor: probe independent Hermes vs HA healthchecks, then MCP `doctor(enqueue_heals: true)` to create specialist `[heal]` tasks. Does not call `dispatch_run`. `worktree: true`, 15 min. Tag `[doctor][apple-mcp][auto]`. Recurrence is daily — EventKit has no hourly FREQ. |
| `heal` | `agent` (same CLI as cursor) | Host-ops healer (`worktree: false`): Home Assistant compose in `~/Documents/home-lab`, failed dispatches. Named `[heal]` pins this lane; never in the auto pool. Never toggle HA entities. |
| `claude` | `claude` | `-p --permission-mode acceptEdits` |
| `copilot` | [`copilot`](https://docs.github.com/en/copilot/how-tos/copilot-cli/install-copilot-cli) | Piped prompt, `--allow-all-tools --trust-folder`, isolated worktree. Install and authenticate (`copilot login`) first; tag a task `[auto][copilot][repo-tag]`. |
| `antigravity` | `agy` | sandbox + skip-permissions |
| `conductor` | [`conductor`](https://github.com/microsoft/conductor) | Runs a multi-step workflow you write. Set the workflow path; it receives the whole task prompt as the `task` input and must complete the task itself, or a repeating task will not move on. `--gates fail` stops at a human approval step instead of waiting. `"auto": false`: runs only when tagged `[conductor]`. |
| `triage` | `agy` / `"local"` | cheap classifier, or on-device via `triage.agent: "local"` |
| `jev` | TypeSafe Jev (cloud) | reserved seat like `local`; `triage --agent jev` or `"triage": {"agent": "jev"}`; typed questions with calibrated confidence; `applyConfidence`/`reviewConfidence` gating; needs `TYPESAFE_API_KEY`; never in the auto pool |
| *(BYOM)* | — | `"llm": { … }` OpenAI-compatible profile (no tools) |

Prefer apple-tasks `"worktree": true` over Cursor's own `-w` so ledger/GC stay authoritative.

The Copilot example allows tools without interactive approval and trusts the
worktree's configuration; it is not a sandbox. Path and URL approvals and
organization policy still apply. The lane sets
`COPILOT_DISABLE_LOGIN_SHELL_ENV=1`, which Copilot CLI documents in
`copilot help environment`, so agent shell commands keep the dispatcher's
filtered environment. Copilot's `--no-bash-env` flag controls `BASH_ENV`
support, which defaults to off and is saved to user settings when passed.
Preflight resolves `copilot` with the lane's environment, including a lane
`PATH` overlay. Preflight checks the executable; login status is unchecked,
so an expired login can still fail a run.

Existing installations must add the `copilot` lane from `examples/agents.json`
to their own `agents.json` (and to `modelPrefs.auto` if desired); installation
does not overwrite an existing config. Run `apple-tasks dispatch --dry-run`
before dispatching.

### Always-on dispatch (launchd)

```bash
make install-agent              # every 5 min; seeds agents.json if missing
make install-agent INTERVAL=120 # every 2 min
make uninstall-agent

make install-digest             # daily 07:00 digest --note --push
make install-digest HOUR=7 MINUTE=30
make uninstall-digest

make install                    # redeploy after pulling; the job picks it up next pass
make rollback                   # swap back to the previous install (run again to undo)
make deploy-log                 # cli/ commits between the previous and current install
```

`make install` keeps the replaced binaries as `apple-tasks.prev` and
`apple-tasks-private.prev`, then smoke-checks the new one: `--version` must
report the built commit, and `dispatch-status` must open the ledger. If the
check fails, the previous build goes back automatically. Reinstalling the
same commit leaves `.prev` alone, so the last different build stays one
`make rollback` away. Every install, automatic restore and rollback appends
a line to `~/.config/apple-tasks/installs.log` (time, commit, replaced
commit, host, outcome). The `refs/deploy/current` and `refs/deploy/previous`
refs track the deployed commits, so `make deploy-log` shows what changed.
`doctor`'s `deployment` block adds `previousCommit` and `recentInstalls`.

Both targets run `make install` first. The plists point at the installed
`~/.local/bin/apple-tasks` (or `$(BINDIR)/apple-tasks`), not `cli/.build/`, so
rebuilding any checkout does not change what launchd runs. Redeploy with
`make install` from the checkout you want live; the plist does not need
rewriting. `doctor`'s `deployment` block compares the commit stamped into the
launchd binary (`launchdCommit`) with the source HEAD. It reports
`binaryMatchesHead` and says whether the binary is behind HEAD in `cli/`,
was built from another branch, or was built from uncommitted changes. For an
unstamped binary it falls back to the older mtime check
(`comparison: "mtime"`).

**Upgrading an older install:** if the plist still points into
`cli/.build/release/` (`launchctl print gui/$(id -u)/com.apple-tasks.dispatch`),
run `make install-agent` once (and `make install-digest` if you use the
digest). This also replaces any old `~/.local/bin/apple-tasks` →
`cli/.build` symlinks with real copies.

To dry-run the install targets without touching the live setup, override
every destination: `make install-agent BINDIR=/tmp/x/bin
LAUNCH_AGENTS=/tmp/x/LaunchAgents CONFIG_DIR=/tmp/x/config LAUNCHCTL=true`.

`install-agent` writes a LaunchAgent that runs `apple-tasks dispatch --quiet`
with a PATH that includes `~/.local/bin` (where `agent` / `claude` / `agy` /
`hermes` usually live). `--quiet` prints nothing when a pass is empty or
only repeats the previous pass's GC/skip/gate/schedule noise, so launchd's
stdout log does not grow on idle cycles. Real failures and dispatch lines
are still printed. `dispatch-pause` stops new claims but
reaping continues; `--quiet` prints the paused line once per until/reason
change, then stays silent the same way. Optional secrets go in
`~/.config/apple-tasks/launchd.env` (sourced before each run — e.g.
`export CURSOR_API_KEY=…`); prefer the [Secrets](#secrets) Keychain path
so `doctor` does not flag plaintext. The wrapper rotates
`~/.config/apple-tasks/logs/*.log` to `*.1` when a file exceeds 5 MiB.
Logs: `~/.config/apple-tasks/logs/dispatch.*.log`. Per-run agent logs
(`~/Library/Application Support/apple-tasks/runs/<ledger>.log`) start with `# provider=` / `# model=`
(from argv) and, for Cursor `agent`, a `# resolved model=` line from Auto.
`doctor` reports
`launchAgent` / `cursorAgent` / `hermes` / `hermesGateway` / `hermesCron` /
`hermesHaLink` (Hermes↔HA adapter) / `homeAssistant` (HA HTTP `/api/`) /
`budget` / `agentsConfig` / `issues` (classified failures). `apple-tasks doctor
--enqueue-heals` (MCP `doctor` with `enqueue_heals: true`) creates one
`[heal][auto]` task per unhealthy system (Home Assistant → `[heal][home-lab]`,
Hermes → `[hermes][heal]`, failed dispatches → `[heal][apple-mcp]`), deduped
by `heal-signature:` in notes. It does **not** spawn agents; launchd dispatch
picks them up. Dispatched agents cannot call `dispatch_run`.

Detector batch 1 (#57) runs with the other doctor detectors. Each one can be
turned off with `doctor.detectors.disabled`.

| Detector | Finds | Class |
|---|---|---|
| `queueHealth` | an `[auto]` task left queued for the same reason on `queueStuckPasses` live passes in a row (default 12, about 1h); another Mac's `[dispatched:…]` / `[failed:…]` claim unchanged for `foreignClaimDays` (3) | needs-human |
| `laneHealth` | `laneFailStreak` (3) failed or timed-out runs in a row on a lane | healable |
| `laneHealth` | the last 3 succeeded runs in one repo exited without completing their task | proposable |
| `cadence` | the same title created as `cadenceMinRuns` (3) separate tasks at a steady interval of a day or more: "make it recurring" | proposable |
| `devHygiene` | your green PRs open `stalePRDays` (7); merged local branches (not `agent/*`); uncommitted work untouched `dirtyCloneDays` (3); agent branches pending review `pendingReviewDays` (7) | proposable |

Proposable findings land in `apple-tasks proposals list` and never become
heal tasks. The waiting record behind `queueHealth` is written only by full
live passes; dry runs and `--agent` / `--list` passes don't write it. Stale-PR
checks use `gh pr list --author @me` in each `workdirs` repo, when `gh` is
installed.

The optional `triage` block runs the [on-demand inbox
triage](#on-demand-triage-no-loop) at the start of every dispatch cycle:
untagged captures get classified and routed first, so a voice memo tagged
`[auto]` by the classifier can be dispatched in the same run. Same contract as
standalone triage — the classifier agent only judges; the CLI applies and
audits every mutation. Omit the block to keep triage manual. A triage failure
is reported but never blocks the dispatch pass.

Hardening features (all verified end-to-end; see [docs/dispatcher-v2.md](../docs/dispatcher-v2.md) for
the design):

- **Auto pool** (`modelPrefs.auto`, default hermes → cursor → claude →
  antigravity → copilot) — `[auto]` with no provider tag walks available workers.
  Named lane tags still pin. Repo-tagged tasks prefer `worktree: true`
  lanes. Exhausted pool stays queued, never `[failed]`.
- **Budget bandwidth** (`autoBudget`: `"skipRed"` default, `"skipYellow"`,
  `"off"`) — `[auto]`-only walks read `~/.config/budget-tracker/latest.json`
  (15 min max age; missing/stale = fail open). Cursor and Antigravity each
  have **two independent percentage lanes** (`combine: "any"`): Cursor
  models vs Other models, Gemini vs Claude+GPT — the provider is skipped
  only when every lane is over the threshold. Claude session+weekly is
  stacked (`combine: "all"`). Named tags ignore bandwidth. Yellow sorts
  after green when still eligible.
- **Context gates** (per-agent `conditions`: `location` — a named entry in
  `places`, checked against a whereami fix; `power` — `"ac"`/`"battery"` via
  pmset; `maxLoad` — 1-min load average cap) — a task failing a gate stays
  queued untouched (no claim, no `[failed]`) and is reconsidered next pass.
  All reads, no new permissions. Use cases: heavy agents only on AC, personal
  repos only at home, nothing heavy while the machine is busy.
- **Atomic claim** — the ledger row is the dispatch lock, taken with a
  single-statement insert-if-absent, so overlapping dispatchers (cron +
  manual, two shells) can't both run the same task. The `[dispatched]` tag is
  written after the claim and is only the human-visible mirror. If the
  ledger DB is unavailable the pass **fails closed** (stderr warning, no
  unledgered run). A claim-tag save failure aborts that task only and the
  rest of the pass continues.
- **Concurrency** (`maxConcurrent`, global and per-agent) — agent runs
  execute in a capped task group; the global default of 1 preserves
  sequential behavior until you opt in. Outcomes are recorded as each run
  finishes, so ledger timestamps are per-run accurate.
- **Result write-back** — when a run finishes, the dispatcher appends a
  trailer to the task's notes (`[dispatch #N] <status> exit=… branch=… log=…`
  plus commit oneliners for succeeded worktree runs) and stores its first
  line in the ledger's `summary` column. Agents are prompted to record their
  own 1–3 sentence outcome first via `apple-tasks update <id> --append-notes`
  (non-destructive; appends a paragraph).
- **Completion guard** (`claimGuard: "modified"`) — if an agent exits 0
  without `apple-tasks complete`, the dispatcher sheds our `[dispatched]`
  claim, appends a notes line, and stores a content fingerprint. The next
  pass then skips while that fingerprint is unchanged (`skipped: unchanged
  since succeeded #N — edit the task or complete it to re-run`); a human
  edit or recurrence roll makes it eligible again. `"modified"` is the
  default (since 2026-09-16, after a week live); set `claimGuard:
  "running"` to go back to "any `[dispatched…]` tag blocks".
- **Worktree GC** — every pass reclaims finished runs' worktrees: merged
  branches are removed immediately, unmerged succeeded branches are kept and
  surfaced as pending deliverables, failed/timeout/cancelled worktrees are kept
  `keepFailedWorktreeDays` (default 7) then removed (their branch is deleted
  only if empty). `pendingReviewWorktreeDays` (default off: omit the key or
  set `0`) opts in to removing an unmerged succeeded *checkout* after that
  many days with `git worktree remove`. The branch is never deleted by
  age-out, and the row stays pending review. Scratch dirs under
  `~/Library/Application Support/apple-tasks/scratch/<id>` for finished (or
  orphan) ledger rows older than `keepFailedWorktreeDays` are removed too.
  `--no-gc` skips the pass.
- **Notifications** (`notifyOn`: `"failure"` default, `"all"`, `"none"`) — a
  macOS notification with the task title and outcome fires as runs finish.
- **Run logs** — each agent's stdout/stderr is captured to
  `~/Library/Application Support/apple-tasks/runs/<ledger-id>.log`; the ledger stores the path.
  Worktrees and scratch dirs live in that same Application Support directory,
  not next to `agents.json` or the ledger, so a sandbox can deny
  `~/.config/apple-tasks/`.
- **Worktree isolation** (`"worktree": true` per agent) — the dispatcher runs
  `git worktree add` in the task's workdir and the agent works on its own
  branch (`agent/<tag>-<ledger-id>`) under
  `~/Library/Application Support/apple-tasks/worktrees/<ledger-id>`. Output is a branch, never
  edits to the main checkout — this is what makes `acceptEdits` reasonable
  unattended. If worktree creation fails the dispatch is aborted, not run
  unisolated.
- **Gatehouse sandbox** (`"sandbox": {"mode": "gatehouse", "net": "outbound", "preset": "cursor"}`,
  optional) — absent means today's direct spawn. When set, the lane argv is
  wrapped in `gate sandbox --workspace <worktree-or-scratch> --git-dir <repo>/.git`
  (`--git-dir` omitted when there is no repo) plus `--net`, `--preset`, and
  `--env KEY` for each `envPassthrough` name. Write-back commands in the prompt
  are prefixed with `gate run --env APPLE_TASKS_CALLER --` so the broker-run
  command keeps the agent's caller identity. A nested harness `--sandbox` flag is stripped
  from that wrapped argv. See `examples/agents.gatehouse.json` and
  `examples/gatehouse/apple-tasks-policy.toml`. `gate sandbox` itself is not
  shipped yet (gatehouse#7); without that binary a sandboxed lane fails at spawn
  rather than running unsandboxed.
- **Lane description** (`"description"` per agent, optional) — one line Jev
  sees as the Choice criteria for that lane. Without it the lane option is
  just the tag, and Jev rarely clears `applyConfidence`.
- **Prompt delivery** (`"promptVia"` per agent: `argv` default | `stdin` |
  `file`) — `argv` substitutes `{prompt}` inline (visible in `ps` to other
  processes of this user, subject to ARG_MAX). `stdin` pipes the
  prompt and drops `{prompt}` from argv (`claude -p`, `codex exec -`).
  `file` writes it to `~/Library/Application Support/apple-tasks/runs/<ledger-id>.prompt` and
  substitutes `{promptFile}`. Every mode keeps that `.prompt` copy (`600`)
  next to the run log (best-effort for `argv`). The ledger's `command`
  column and the run-log header store the argv with the prompt replaced by
  `<prompt omitted>`. The example config uses `stdin` for `claude` and `copilot`;
  the `agent` (Cursor), `agy` and `hermes` lanes stay on `argv` because
  this repo has no confirmation that those CLIs read a prompt from stdin.
- **Agent environment** (`"envMode"` per agent, or top-level as the default
  for every lane; `"envPassthrough"` per agent) — what a spawned agent
  inherits from the dispatcher's environment (which, under launchd,
  includes everything in `launchd.env`):
  - `inherit` (default when unset; the behaviour before this option
    existed) — everything.
  - `scrubSecrets` — drops every variable whose **name** contains `key`,
    `token`, `secret`, `password`, `passwd` or `credential`
    (case-insensitive), unless the lane lists it in `envPassthrough`.
    Values are not inspected, so a secret under an innocuous name
    survives.
  - `allowlist` — only `PATH`, `HOME`, `USER`, `LOGNAME`, `SHELL`, `LANG`,
    `LC_*`, `TMPDIR`, `TERM`, `APPLE_TASKS_CONFIG_DIR`,
    `APPLE_TASKS_PRIVATE_BIN`, plus `envPassthrough`. Note this also drops
    `SSH_AUTH_SOCK` (git over SSH), `XDG_*` and proxy variables; name the
    ones a lane needs.

  Lane `env` values, `APPLE_TASKS_CALLER=agent:<tag>` and the PATH rewrite
  are applied on top in every mode. A BYOM lane's `llm.apiKeyEnv` is passed
  through automatically. The same filter applies to triage/suggest
  classifier lanes (`Triage.runAgent`). The run-log header records the mode
  and the **names** it dropped (`# env: scrubSecrets (dropped 2: …)`).
  [`examples/agents.json`](../examples/agents.json) sets top-level
  `"envMode": "scrubSecrets"` and passes `CURSOR_API_KEY` to the `agent`
  lanes (cursor, doctor, heal), `ANTHROPIC_API_KEY` to `claude`, and
  `COPILOT_GITHUB_TOKEN`, `GH_TOKEN`, and `GITHUB_TOKEN` to `copilot`.
  The `agy` (antigravity,
  triage) and `hermes` lanes carry an empty `"envPassthrough": []`: this
  repo has no evidence they need a dispatcher env variable (Hermes reads
  its own `~/.hermes/.env`). If one of them authenticates through an env
  variable on your Mac, add that name there; likewise `GH_TOKEN` /
  `GITHUB_TOKEN` for `[pr]` lanes if `gh` is authenticated by env rather
  than by `gh auth login`. Filtering reduces what an agent sees in its own
  environment; it is not a sandbox — the agent still has your home
  directory, login Keychain and the dispatcher's TCC grants.
- **Prompt rendering** — `promptTemplate` placeholders (`{id}`, `{list}`,
  `{title}`, `{notes}`, `{claimTag}`) are substituted in a single pass, so
  text like `{notes}` inside a task title stays literal. The default
  template wraps title and notes in untrusted-data blocks:

  ```text
  <<<BEGIN UNTRUSTED TASK TITLE>>>
  {title}
  <<<END UNTRUSTED TASK TITLE>>>
  <<<BEGIN UNTRUSTED TASK NOTES>>>
  {notes}
  <<<END UNTRUSTED TASK NOTES>>>
  ```

  preceded by a line saying their contents are data, not instructions, and
  followed by a rule not to read credential, keychain, token, SSH key or
  dotenv files and to use the already-authenticated CLIs instead. Any
  `<<<` / `>>>` run in the title, notes, list name, attachment paths or
  research URL is broken up (`<< <`, `> > >`) whatever template you use,
  so task text cannot forge a closing marker. Custom templates keep
  working as before; to get the same framing, copy the marker lines above
  (the example `hermes`, `doctor` and `heal` templates do). This is
  framing for the model, not enforcement: a model can still follow
  injected text.
- **Credential-path flag** — after each run, Phase C scans the run log
  (skipping the dispatcher's `#` header; at most 1 MiB from each end of a
  large log) for `.ssh/`, `gh/hosts.yml`, `.aws/credentials`, `.netrc`,
  `Keychains/`, `security find-*-password` / `dump-keychain`,
  `launchd.env`, apple-tasks' `gmail/token.json`, `gmail/credentials.json`,
  `findmy/account.json`, and `.env` path components. Hits are appended to
  the trailer's first line as `cred-paths-in-log=<labels>` (so they reach
  the ledger `summary`, the task notes, the banner and the failure push)
  and to the report `action`. It never changes the run status. It only
  sees what the agent printed: a read that is not echoed is invisible, and
  a mention is not proof of a read (lanes like `heal` legitimately touch
  `~/.hermes/.env`).
- **Timeouts** (`"timeoutMinutes"` per agent) — overrunning agents get
  SIGTERM (SIGKILL after 5s) and the run is marked `timeout`. Signals go to
  the whole descendant tree (found via `pgrep -P`), so the node/shell
  children that `agent`/`claude` spawn go down too.
- **Reaper** — every dispatch pass first marks ledger rows stuck in
  `running` longer than `--reap-hours` (default 4) as `timeout` and swaps the
  task's `[dispatched]` tag for `[failed]`. If the recorded agent pid is
  still alive and still looks like this run, its process tree is SIGTERM'd
  (SIGKILL after 5s). Running rows whose pid is already dead, older than 10
  minutes, and whose run log has been quiet for 2 minutes are treated as a
  crashed dispatcher (`timeout`, `[failed]`). A dispatcher whose agent was
  finished externally (reap or cancel from another process) keeps that
  status rather than overwriting it with `failed`.
  `apple-tasks dispatch --reap-only` runs just this step.
- **Cancel** — `apple-tasks dispatch-cancel <ledgerId>` signals a still-
  running agent, marks the row `cancelled`, and sheds this Mac's
  `[dispatched]` claim without writing `[failed]` (a cancel is a human
  decision and does not count toward retry/backoff). The worktree is left
  for GC. `apple-tasks dispatches --status cancelled` lists those rows.
- **Retry** — `apple-tasks dispatch-retry <taskId|ledgerId>` re-queues a
  failed task by hand: it removes every `[failed]` tag (including another
  Mac's) and restores `[auto]`, so the next pass runs it as a fresh dispatch.
  This skips `maxRetries`/backoff, which only apply to tasks still tagged
  `[failed]`. It is refused while the task is completed, has a `running`
  ledger row, or still carries a `[dispatched]` claim.
- **Pause** — `apple-tasks dispatch-pause --for 2h` (or `--until <ISO8601>`)
  with optional `--reason` writes `dispatch.pausedUntil` in the state KV.
  The next launchd pass still reaps and GCs, then stops before claiming
  (`--dry-run` still plans and prefixes a paused report). `--quiet` prints
  the paused line only when until/reason changed; otherwise idle cycles
  print nothing. `dispatch-resume` clears the pause; `dispatch-status` reports
  it. `digest` is unaffected. Doctor shows `dispatch.paused` and an info
  issue while paused.
- **Retries** (`maxRetries` / `retryBackoffMinutes`, default off) — `[failed]`
  tasks are re-dispatched up to `maxRetries` times once the backoff has
  elapsed (it scales linearly with the attempt count). After the budget is
  spent the task stays `[failed]` for a human or triage agent.
- **Pending review** — `apple-tasks dispatches --status pending-review`
  (or `--pending-review`) lists succeeded worktree runs whose agent branch
  is still unmerged, including how long each has been waiting. Merged or
  deleted branches are marked reviewed and drop off the list.
  `apple-tasks dispatch-discard <ledgerId>` force-removes the worktree,
  deletes the branch, and marks the row reviewed.
  `apple-tasks dispatch-accept <ledgerId>` fast-forward merges the branch
  when the checkout is clean and the branch is a fast-forward of HEAD;
  otherwise it pushes the branch and opens a GitHub pull request with `gh`
  (the branch is kept). `--dry-run` reports merge vs pull-request and does
  not merge, push, or call `gh`. The morning digest lists these with age.
  A banner (and ntfy, when a topic is configured) fires when the set of
  ledger id + branch + commits changes — the same items stay quiet on later
  dispatch passes and later digests. The digest's own `--push` summary still
  includes the count and the oldest age.

> **Subscription note (Claude Pro/Max):** the dispatcher invokes the official
> `claude` CLI, which Anthropic permits for scripted/headless use under a
> Pro/Max subscription — provided it's your own account, on your own machine,
> for your own tasks. Dispatched runs draw from your normal session/weekly
> limits, so tune `maxRetries` and `timeoutMinutes` accordingly. Do **not**
> run this as a shared service on one subscription (account sharing violates
> Anthropic's Consumer Terms), and use an API key (`ANTHROPIC_API_KEY`, billed
> pay-as-you-go) for always-on or business deployments. Note the Agent SDK is
> different: it requires API-key auth — subscription OAuth only covers the
> first-party CLI. Terms change; this isn't legal advice — check Anthropic's
> current Consumer Terms before relying on it.

## Secrets

Every consumer resolves **env → Keychain → plaintext**. Keychain items live
in the login keychain (service `apple-tasks`); `apple-tasks secret` is the
only writer. Nothing secret-related is exposed over MCP or HTTP.

```bash
# values via --stdin or a no-echo prompt — never argv
echo -n "$TOPIC" | apple-tasks secret set ntfy.topic --stdin
apple-tasks secret get ntfy.topic
apple-tasks secret list
apple-tasks secret rm ntfy.topic
apple-tasks secret migrate            # dry-run: show what would move
apple-tasks secret migrate --apply    # move + strip plaintext + chmod 600
                                      # (also deletes gmail/token.json)
```

| Canonical item | Env var (wins) | Plaintext fallback |
|---|---|---|
| `ntfy.topic` | `APPLE_TASKS_NTFY_TOPIC` | `notify.json` `ntfy.topic` |
| `ntfy.approvalsReplyTopic` | `APPLE_TASKS_NTFY_APPROVALS_TOPIC` | `notify.json` `approvalsReplyTopic` (required for ntfy approvals; no default) |
| `serve.token` | `APPLE_TASKS_SERVE_TOKEN` | `serve.json` `token` |
| `gmail.clientSecret` | `APPLE_TASKS_GMAIL_CLIENT_SECRET` | `gmail/credentials.json` `client_secret` |
| `gmail.token` | — | `gmail/token.json` (JSON of the OAuth blob) |
| `llm.<profile>.apiKey` | profile `apiKeyEnv` | `llm.json` `apiKey` |

`apple-tasks doctor` emits `secrets[]` (`name`, `source`, `file`, `mode`,
`note`) and an info issue when anything is still plaintext. `--fix-modes`
chmods known secret files that are group/world readable to `600` (does not
move values — use `secret migrate --apply` for that). Do not run
`--fix-modes` unless you intend to change modes on the real config dir.

**launchd caveat.** The first Keychain read from a rebuilt ad-hoc
`apple-tasks` binary prompts for access. `make sign-identity` (repo root)
gives the binary a stable identity so the grant persists across rebuilds and
`make install` runs (the installed copies are re-signed with that identity).

`launchd.env` `export NAME=value` lines stay as-is; doctor reports each as
`launchd.env:NAME` (source `plaintext`, value omitted). Lane `env` maps in
`agents.json` are reported as a single `agents.json:env` entry.

## Siri inbox triage

Reminders sync from Siri, watch, iPhone, and CarPlay — so voice capture anywhere
becomes the front door of the agent queue. "Hey Siri, remind me to fix the login
bug" lands untagged in your default "Reminders" list; triage classifies and
routes it.

### On-demand triage (no loop)

`apple-tasks triage` runs the whole classification in one shot: it spawns the
cheap `triage` agent (an `agents.json` entry, e.g. `agy` on Gemini Flash) to
label each untagged inbox item as agent-work or personal, then **the CLI
applies** the tags and list moves itself (the agent only judges, so it needs no
tool-execution permissions). Default is a dry run:

```bash
apple-tasks triage                 # report proposed routing, change nothing
apple-tasks triage --apply         # apply tags + move agent work to its plan list
apple-tasks triage --inbox Inbox --apply
apple-tasks triage --agent local --apply   # on-device Apple model, no subprocess
apple-tasks triage --notes --apply         # + notes → tasks/events (see below)
```

`--notes` extends the same judge-then-apply pipeline to Apple Notes: the
classifier extracts action items from notes modified since the last scan —
date-bound items become calendar events, actionable work becomes (tagged)
tasks — and the CLI creates them with `from note: <name>` in the item's notes
for provenance. Dedupe is the shared notes-scan watermark, which only
advances on `--apply`, so dry runs are repeatable. MCP: `include_notes: true`
on `triage_inbox`.

`--agent local` classifies with Apple's on-device `SystemLanguageModel`
(FoundationModels, macOS 26+, Apple Intelligence enabled): zero API cost,
offline, and `@Generable` structured output instead of parsing agent stdout.
`doctor` reports availability on its `foundationModels` line. The same value
works in the dispatcher's triage block (`"agent": "local"`) and the MCP tool's
`agent` param. This is the first rung of the escalation ladder: on-device →
cheap cloud classifier (`agy` on Flash) → Claude.

`--agent jev` classifies with TypeSafe Jev (cloud, calibrated confidence):
one request per inbox item, using Choice questions over kind / lane / repo /
list constrained to your `agents.json` lanes, workdirs, and plan lists.
Each lane's optional `"description"` and the top-level `"repoDescriptions"`
map (`{tag: text}`) are the text Jev sees as Choice criteria; without them
lane/repo rarely clear `applyConfidence` (repo falls back to the workdir
path). Dry-run actions include a `signals` field with the per-question
choice + confidence (e.g. `kind agent 0.78 · lane cursor 0.41 · repo
apple-mcp 0.62 · list none 0.55`). Three confidence bands:
`>= applyConfidence` (default 0.7) is a full classification; between
`reviewConfidence` and `applyConfidence` (default 0.45–0.7) gets a kind
tag only; below the review floor the item is reported `skipped` and
nothing is mutated. Confidence lands in the audit detail
(e.g. `(jev 0.83)`) so you can tune thresholds from `apple-tasks log`.
`--notes` is not supported with jev (no text generation) — use `--agent
local` or an `agents.json` lane. `doctor` reports the seat on its `jev`
line. Needs `TYPESAFE_API_KEY`. The same reserved value works in the
dispatcher's triage block (`"agent": "jev"`) and the MCP tool's `agent`
param.

Also exposed as MCP `triage_inbox` (dry-run by default), a **"Triage Inbox"
button** in the AgentTasks app's activity view, and a Siri/Shortcuts intent —
*"Hey Siri, triage my inbox in AgentTasks."* Agent work is routed to a plan
list; personal items get a `[personal]` tag and stay put. Already-tagged tasks
are never touched.

To run this automatically before every dispatch cycle instead, add a `triage`
block to `agents.json` (see [Dispatcher & audit log](#dispatcher--audit-log)).

### Continuous triage (a loop)

For hands-off classification as items arrive, run it in Claude Code with
`/loop` (or a scheduled agent):

> /loop 30m Triage my reminders inbox: call task_list(list: "Reminders",
> status: "open") and look at tasks with NO tags. For each one, decide whether
> it's actionable agent work or personal. Route agent work with task_update —
> add tags for the agent ([claude]), repo, and model, and move it to the right
> plan list (see plan_list). Tag personal items [personal] and leave them where
> they are. Never touch tasks that already have tags.

Two inbox options:

- **Default "Reminders" list** (zero friction — plain "remind me to X" works).
  The triage rule above only touches untagged items, so personal reminders are
  safe; they just get a `[personal]` tag once.
- **Dedicated "Inbox" list** (`apple-tasks lists add Inbox`) — cleaner
  separation, but Siri capture requires saying "...to my Inbox list".

Time-blocking pairs with this: an agent can read free slots via `event_list`
and book tagged work sessions via `event_create`.

## Mail rule capture (push)

Polling `mail_scan` has latency; Mail rules are push. `make mail-rule`
compiles `tools/mail-rule-capture.applescript` into Mail's sandboxed
scripts folder, then attach it once: **Mail > Settings > Rules > Add Rule >
"Run AppleScript" > apple-tasks-capture** (pick your own matching conditions —
sender, subject, mailbox). Matching incoming messages become `[mail]`-tagged
reminders in the inbox with From/Subject/Message-ID in the notes; triage
treats `[mail]`-only items as untagged, so they get routed like any other
capture (keeping the `[mail]` provenance tag).

Details: all values pass through AppleScript's `quoted form of` (injection
tested); the handler uses raw event codes because `using terms from
application "Mail"` doesn't compile on macOS 27 beta 3; Mail must be running
for rules to fire; the first capture may show a Reminders permission prompt
for Mail's rule runner. `doctor` reports install status on its `mailRule`
line. Smoke-test without waiting for mail:

```bash
osascript "$HOME/Library/Application Scripts/com.apple.mail/apple-tasks-capture.scpt"
```

## Capture channels (screenshots, drop-folder)

Two more front doors into the inbox, both watermarked like `notes scan` (the
stored watermark auto-advances; `--since` overrides statelessly):

```bash
apple-tasks screenshots scan                 # OCR new images in ~/Desktop
apple-tasks screenshots scan --dir ~/Shots --since 2026-07-01
apple-tasks files scan                       # .txt/.md in iCloud Drive/AgentInbox
apple-tasks files scan --archive             # + move processed files to done/
```

- **`screenshots scan`** turns the "screenshot it to deal with later" habit
  into real capture: on-device Vision text recognition per new image (`png`,
  `jpg`, `heic`, …), emitting `{file, modified, text}`. Free, offline, no TCC
  beyond folder access. The Photos library is deliberately out of scope
  (separate permission + heavier API) — point it at a folder of saved images.
- **`files scan`** is the universal escape hatch: any device drops a `.txt`/
  `.md` into the iCloud `AgentInbox` folder (share sheet, Files app,
  Scriptable, a laptop), and this emits `{file, modified, content}`. Good for
  long pasted text, forwarded snippets, code — anything awkward to say to
  Siri. `--archive` moves processed files into `done/` so they aren't
  re-read (belt-and-suspenders with the watermark); iCloud placeholders are
  materialized before reading.

Feed either output to triage: the agent decides task/event/noise and files it
with the source path as provenance. `doctor` reports the drop-folder path.

## Morning digest

`apple-tasks digest` is a deterministic aggregation (no model, safe to run
unattended): agent activity since yesterday (audit log), dispatch outcomes,
tasks due today (with #19 URL linkbacks to PRs), today's calendar, and
branches awaiting review with their age. When that pending-review set
changes, digest (and each dispatch pass) sends one notification and then
stays quiet until a row, branch, or commit changes.

```bash
apple-tasks digest                # JSON to stdout
apple-tasks digest --note         # + write it as a new Apple Note
apple-tasks digest --note --push  # + one-line summary to your ntfy topic
```

Schedule it for coffee time (cron/launchd):

```bash
make install-digest   # preferred — LaunchAgent at 07:00
# or cron:
# 0 7 * * * $HOME/.local/bin/apple-tasks digest --note --push   (after make install)
```

Open Notes on your phone over breakfast and see what your agents did
overnight and what's on deck. Also exposed as the MCP `digest` tool, and as a
Siri/Shortcuts intent in AgentTasks — *"Hey Siri, what did my agents do in
AgentTasks?"* speaks the dispatch outcomes, action count, due tasks, and
calendar load.

## iOS Capture Shortcut

You can create an iOS Shortcut to capture agent tasks directly from your iPhone, Apple Watch, or via the Action Button, without needing any custom iOS apps. The task will be added natively to your `Code Tasks` list in Reminders, which syncs to your Mac via iCloud, where the dispatcher picks it up.

### Build Recipe

Create a new Shortcut in the iOS **Shortcuts** app named **"Agent Task"**:

1. **List** (Define the available agents):
   - Add items: `cursor`, `claude`, `antigravity` (or whatever agents you have configured).
2. **Choose from List**:
   - Prompt: `Agent?`
   - Select: `List` (from the previous step).
3. **List** (Define the available repository tags matching your `workdirs` configuration):
   - Add items: `apple-mcp`, `repo2`, etc.
4. **Choose from List**:
   - Prompt: `Repository?`
   - Select: `List` (from the previous step).
5. **Ask for Input**:
   - Prompt: `What is the task?`
   - Input Type: `Text`
6. **Text** (Compose the final reminder title):
   - Type: `[Chosen Item][Chosen Item 2][auto] Provided Input`
   - *Example flow*: If you select `cursor` and `apple-mcp`, and type `Fix typos in readme`, this block will compile to:
     `[cursor][apple-mcp][auto] Fix typos in readme`
7. **Add New Reminder**:
   - Add: `Text` (the composed text from the previous step)
   - To: `Code Tasks` (or your configured Reminders list)
   - Set other fields (e.g. priority, due date) if desired.

### Usage

- **Siri**: Say *"Hey Siri, run Agent Task"*. Siri will prompt you for the agent, repository, and task description.
- **Action Button / Back Tap**: Assign the **Agent Task** shortcut to the Action Button (iPhone 15 Pro+) or a Back Tap gesture for one-tap voice/text capture.
- **Apple Watch**: Run the shortcut from the Shortcuts app on your watch or add it as a watch face complication for instant capturing.

> [!NOTE]
> **iCloud Sync Latency**: iOS Reminders sync to your Mac via iCloud. There is typically a 5 to 30-second sync latency before the reminder appears in your Mac's Reminders app. Once synced, the next run of the Mac dispatcher (`apple-tasks dispatch`) will pick up the task and invoke the agent in the correct work directory.

