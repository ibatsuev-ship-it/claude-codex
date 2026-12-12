# codex in Claude Code through the CLI - how it works

A setup in which Claude Code asks **codex** (OpenAI) while it works: a second opinion on code,
a check of its reasoning, two models arguing over one diff. The typical request: "does codex agree?".

Installation is in `INSTALL.md`. This file covers the design and the failure modes.

The earlier MCP version of this package has been removed from the repository: it does not work
with `codex-cli 0.155.1`. Its last revision is available under the tag `mcp-2026-09-07`.

## Why not MCP

The earlier package (`codex-mcp-integration`, 2026-09-07, tag `mcp-2026-09-07`) connected codex
as an MCP server (`codex mcp-server`). `codex-cli 0.155.1` (2026-09-22) removed that subcommand:
`codex mcp-server` now falls through to the interactive TUI and dies with
`stdin is not a terminal`, and Claude Code reports `codex (CONNECTION_CLOSED)` at startup.
Restarting the session does not help.

There is no replacement for the MCP mode: `codex app-server` is a JSON-RPC daemon with its own
protocol, and Claude Code cannot attach it as an MCP server. Downgrading codex brings
`mcp-server` back, but older builds do not serve current models (that happened with
`gpt-6-astra` on 2026-09-05). So codex is run as an ordinary program through Bash, via the
`codex-ask` wrapper.

## Components

| Component | Where | Purpose |
|---|---|---|
| `codex` CLI | in PATH (`npm i -g @openai/codex` or brew) | the Codex client itself |
| auth | `~/.codex/auth.json` | ChatGPT plan, `codex login` |
| codex config | `~/.codex/config.toml` | default model and reasoning effort |
| wrapper | `~/.claude/bin/codex-ask` | runs codex, captures the thread id, checks for context compaction |
| rules | `~/.claude/codex-rules.md`, imported from `~/.claude/CLAUDE.md` | model and thread discipline - the main value of the package |
| Herdr (optional) | `hc` in PATH, `HC_TERMINAL_SOCKET` set | when present, each call runs in a Herdr sub-terminal (see "Inside Herdr") |

The rules file belongs to the package: the skill overwrites it on every update. `~/.claude/CLAUDE.md`
holds only the import line and, under it, the user's own overrides, which the skill never touches:

```
## codex

@~/.claude/codex-rules.md

Local overrides (take precedence over the imported codex rules):
- ...
```

The file lives outside `~/.claude/codex-cli/` because updating the package moves that directory
aside.
It is loaded into every session, so it holds only what a normal call needs; diagnostics live in
this README.

There is no hook any more. The old `PostToolUse` hook looked for context compaction across every
codex session on the machine and could not tell whose thread it was. The wrapper knows its own
thread id and checks only its own part of the log.

## What codex-ask does

```
codex-ask new    [--dir D] [--sandbox read-only|workspace-write|danger-full-access] [--network] [--effort E] [--model M] [--out P] [--title T] [--no-herdr] PROMPT
codex-ask resume SESSION [--dir D] [--out P] [--title T] [--no-herdr] PROMPT
```

1. Creates a fresh directory per call (`codex-<time>-<pid>-<random suffix>`) and prints its path
   first - even if the wrapper is killed later, the results can still be found.
2. For `resume`, takes the thread lock (`~/.cache/codex-ask/locks/<id>.lock`). If it is busy,
   exits 75 at once without starting codex. Then records where the thread log currently ends.
3. Runs `codex exec --json` (or `codex exec resume --json`) with the prompt file on stdin; events
   go to `events.jsonl`, stderr to `stderr.log`, the final answer to `answer.md`. Every call gets
   `-c approval_policy="never"` (see "Sandbox").
4. Forwards SIGTERM/SIGINT/SIGHUP to codex; if codex has not stopped within 10 seconds, sends
   SIGKILL to the whole process group. The thread lock on the codex side is released.
   codex runs its tool commands in their own process groups and does not stop them when it is
   signalled (they would outlive it, reparented to launchd). So while codex runs, the wrapper
   remembers its descendants once a second (pid, process group, start time) and on a signal
   stops them too; a remembered pid is signalled only if its start time still matches.
5. After exit, confirms from the events that the thread is the right one (exactly one UUID; on
   `resume`, equal to the requested one) and scans the thread log
   `~/.codex/sessions/.../rollout-*-<id>.jsonl` from the recorded point for compaction events.
6. Prints the summary and the answer. Exit status: codex's own; 75 - thread busy; 128+N - stopped
   by signal N; 1 - codex exited 0 but the turn did not complete or the thread was not identified.

Sample summary:

```
out_dir: /tmp/.../codex-20260923T104243-60254-f73209
session_id: 00000000-0000-0000-0000-000000000000
status: ok (exit 0)
usage: input 29211 (cached 24320), output 11, reasoning 0
compactions: none
----- answer -----
...
```

## Inside Herdr

When `HC_TERMINAL_SOCKET` is set, its socket exists and `hc` is in PATH (and neither `--no-herdr`
nor `CODEX_ASK_HERDR=0` is given), the call runs in a Herdr sub-terminal of the calling agent:

1. The wrapper creates `out_dir` as usual. For `resume` it first checks the thread lock and exits
   75 without opening a terminal if the thread is busy.
2. It creates a private control directory `~/.cache/codex-ask/runs/<out_dir name>/` (0700,
   outside anything codex can write) with `job.json` (0600): the call's parameters, umask, lock
   directory and the caller's environment. A Herdr terminal gets the Herdr core's environment,
   not the caller's (PATH, CODEX_HOME and the rest would be wrong). The directory is removed when
   the call has ended.
3. `hc run --bg --json --no-notify --name codex-<title slug>-<4 hex> --cwd <dir> -- python3 -I codex-ask
   __herdr-worker <control dir>` starts the worker. The worker takes the job with an atomic
   rename and deletes it after reading; the wrapper can withdraw a job no worker has taken with
   an unlink. Exactly one of them succeeds, so a call never runs twice. `--no-notify`: Herdr does not type notes into the
   agent's input. No `--rm`: the finished terminal stays for inspection (`hc rm tN` removes it).
   No `--outlive-parent`: it ends when the Claude session's terminal ends.
4. The worker runs the same call as above, but keeps codex in its own process group (no new
   session), draws the screen described below from `events.jsonl`, records its pid and start
   time, and at the end writes `result.json` atomically to the control directory and prints the
   summary.
5. The wrapper prints `herdr: codex runs in terminal tN (...)`, polls `result.json` and
   `hc get tN` every 2 s, and prints the worker's summary and answer. A signal to the wrapper
   kills the terminal (`hc kill`; if Herdr does not answer, SIGTERM to the worker after checking
   its pid and start time) and is reported as `interrupted`, exit 128+N. If the worker has not
   reported within 60 s, the wrapper kills the terminal.
6. If the terminal ends without a result, the wrapper looks for processes of this call (their
   command line names this call's `answer.md`) and the worker. None left: `terminal tN ended
   without a result (...); no codex process of this call is left and the thread lock is free`.
   Otherwise, or when Herdr could not be observed: `... the end of the call is NOT confirmed`
   with the pids - do not call the thread again until they are gone.

### What the person sees

The sidebar lists a sub-terminal by its name, and a click opens its screen, so both must say
what the call is about without the parent session's context (user request, 2026-12-12):

- **Name:** `codex-<slug>-<4 hex>`, the slug made from `--title` (Russian is transliterated),
  else from the prompt's first line. Herdr allows 1-32 of `a-z 0-9 - _`. The 4 hex digits come
  from `out_dir`; if a live terminal already has the name, `hc run` refuses and the call runs
  directly with a warning. The title also goes to the terminal title (OSC 2).
- **Header:** the title; who asked (the caller's terminal, its title and `where` label, from one
  `hc get`); new thread or the thread id and which call in it this is; model, effort and
  sandbox (for a resumed thread - the thread's own, from its rollout); directory; `out_dir`.
- **Prompt:** the prompt file, wrapped; over 150 screen lines - its start and its end.
- **Work:** each command when it starts and how it ended (`ok` or the exit code with the last
  output lines), codex's messages (over 400 screen lines: the start and the end), edits,
  searches, plan updates, errors. While codex
  works, the last line is redrawn every second: what it is doing now and for how long.
- **Result:** the same summary the caller gets. The answer is not repeated when it is the last
  message and that message is on screen whole.
- **Icon:** Herdr picks a terminal's icon from the program that runs in it, and here that is
  Python (on macOS the process is named `Python`). To get the Codex icon, tell Herdr in
  `~/.config/herdr-app/programs.json` that `Python` is an interpreter - then it looks at the
  script's name - and that `codex-ask` is Codex (checked on macOS, 2026-12-12; ordinary Python
  scripts keep the Python icon):

  ```json
  { "programs": { "codex": { "match": ["codex-ask"] } }, "interpreters": ["Python"] }
  ```

  Merge it into an existing file by hand; the skill does not edit Herdr's settings.

All of this is the `Screen` class and is display only, and the caller's result never depends on
it. An error while the screen is built or its header is drawn is skipped (after a header error
the work log is still drawn); an error while events are drawn turns the display off, and the
summary is then printed plainly if the terminal still takes output. In every case the call goes
on. The worker does not report an agent
status (OSC 7501): a terminal that does becomes an agent of its own in Herdr - counted in the
Agents heading, shown on the rail, marked "done" when it finishes - which is noise for a helper
whose result goes to its parent.

Verified on hc 0.1.23: `hc kill` sends SIGHUP, then SIGTERM after about 0.5 s and SIGKILL after
about 1 s, to the terminal's whole process group; a process in another session survives it. A
sub-terminal ends when its parent's program ends. `hc wait` and `hc kill` exit 0 whatever
happened; the result is in their JSON. A terminal name is free again once the terminal with it
has finished, so the wrapper addresses terminals by address (`t1d`). `codex exec` has no `--no-daemon`
option (Herdr starts interactive Codex with it); whether `exec` ever uses a shared daemon was not
verified - in the tests each call had its own `codex exec` process tree.

If `hc run` refuses, hangs (30 s) or answers something unreadable, the wrapper withdraws the job.
If that works, no worker can run it, and the call runs directly with a `warning:`. If a worker has
already taken it, the wrapper uses its terminal only if `hc get <name>` shows this call's control
directory in the terminal's argv (a name can belong to another terminal); otherwise it prints
`warning: ... following the worker itself` and waits for the worker by its pid and start time
and for its result file. The same happens when Herdr later stops knowing the terminal. A worker
that has not reported within 60 s is withdrawn if it never took the job (`nothing ran`), else
its terminal is killed. If neither Herdr nor the process table can tell whether the worker still
runs for 60 s, the call ends with `NOT confirmed`. Undecodable output from `hc` or `ps` is read
with replacement characters, never as a crash.

## The two rules this exists for

### 1. The model is explicit

The model is pinned in `~/.codex/config.toml` and built into the wrapper (`DEFAULT_MODEL`). The
identifier is the **slug** from `~/.codex/models_cache.json`, not the display name: "GPT-6.3-Astra"
is `gpt-6.3-astra`. On `resume` the caller cannot set a model, sandbox or effort: the thread
stays on the ones it was created with. codex itself kept them on 0.155.1, but on 0.169.1 a bare
`codex exec resume` applies the `config.toml` defaults instead (verified 2026-11-18), so the wrapper
reads the thread's first `turn_context` from its rollout and passes the model (`-m`), sandbox
(`-c sandbox_mode=...`, plus `sandbox_workspace_write.network_access`) and effort
(`-c model_reasoning_effort=...`) back explicitly. If the rollout cannot be read, it prints a
`warning:` saying which settings fell back to the defaults.

Fallback: on `'<model>' is not supported when using Codex with a ChatGPT account`, retry once on a
fresh thread; if it is refused again, start a new thread with `codex-ask new --model <fallback>`
and tell the user that the primary model is broken. The fallback slug is the one named in
`~/.claude/codex-rules.md`, chosen at install time (skill step 4). If the rules name no fallback,
there is none: report the refusal and stop - do not pick another model on your own. The fallback
is never a default.

`-c` is deprecated since codex 0.175 and accepts only a fixed list of legacy keys; any other key
ends the call with `unknown configuration field`. The wrapper passes four keys this way -
`approval_policy`, `model_reasoning_effort`, `sandbox_mode` and
`sandbox_workspace_write.network_access` - and all four are accepted on 0.177.3 (checked
2026-12-12). There is no dedicated flag for them on `codex exec resume`, so they stay on `-c`;
if a later codex drops one, the call fails at once with that message and the wrapper needs a
change.

Profiles: in 0.155.1 `-p NAME` layers the file `$CODEX_HOME/NAME.config.toml`; the old
`[profiles.*]` tables in `config.toml` are not what `-p` loads. The wrapper uses no profile.

### 2. One thread per task flow

The OpenAI prompt cache matches request prefixes. Continuing a thread keeps the earlier
conversation as an identical prefix; a new thread sends the project context again. Measured
2026-04-28: two fresh threads back to back took roughly twice the inference time of one shared
thread. A cache hit is never guaranteed even on a shared thread, but there is no reason to lose it
where it can be kept.

## Sandbox (verified on 0.155.1; the approval policy on 0.177.3)

- `exec` never asks for approval. Anything the sandbox does not allow is refused immediately.
  Since codex 0.174 `exec` takes the approval policy from the config or the thread instead of
  forcing `never`, so the wrapper passes `-c approval_policy="never"` on every call (verified on
  0.177.3: without it the thread gets `on-request` and each call prints a warning to stderr).
  The "waiting for permission" hangs seen under MCP do not happen on the CLI.
- `read-only` (the wrapper default): agent commands cannot write anywhere, project included, and
  have no network (DNS does not resolve).
- `workspace-write --network`: writes inside the run directory, plus temp and any configured
  writable roots, and network access (`curl` gets 200). For network without write access to the
  project, run with `--dir` set to a temporary directory outside the project.
- The codex client itself writes outside the sandbox: the session log, auth refresh and, for git
  repositories, trust entries in `~/.codex/config.toml`.

## Parallel Claude sessions (verified on 0.155.1)

- Separate threads run concurrently without conflict (verified with three).
- Two simultaneous calls on one thread are impossible: the second `codex-ask` gets 75 from the
  lock, and a bare `codex exec resume` is refused by codex with `already has an active writer`.
  The log stays intact.
- The ChatGPT plan quota and `auth.json` are shared by all sessions.

## Failure modes

| Message | What it is | What to do |
|---|---|---|
| `codex (CONNECTION_CLOSED)` at Claude Code startup | an MCP entry from the old package is still registered | remove it (`INSTALL.md`, migration) |
| `stdin is not a terminal` | a codex subcommand that does not exist (e.g. `mcp-server`) | check `codex --help` |
| `status: FAILED (exit 75)`, `BUSY` | the thread is in use by another call | wait; do not start a second one |
| `already has an active writer` | a bare `codex exec resume` hit a thread that is in use | same as `BUSY`; go through the wrapper |
| `'<model>' is not supported when using Codex with a ChatGPT account` | wrong slug, or the plan's model list changed | check the slug; if still refused, the fallback procedure above |
| `The '<model>' model requires a newer version of Codex` | the CLI is older than the model | update codex |
| a newly released model is `not supported` and is missing from `~/.codex/models_cache.json` | the CLI is older than the model: the server lists models per client version (`gpt-6.3-astra` appeared only with 0.177.3) | update codex - when no codex call is running (`pgrep -fl 'codex exec'`) - then probe the model again |
| `unknown configuration field ... for -c/--config` | this codex no longer accepts one of the wrapper's `-c` keys | see "The model is explicit"; the wrapper must pass that setting another way |
| `WARNING: This thread is configured to ask a human for approval` in `stderr.log` | the thread was created or continued without `approval_policy="never"` (a bare `codex exec`, or a wrapper older than 2026-12-12) | harmless for a read-only review; the current wrapper sets the policy on every call |
| `Your access token could not be refreshed…` | auth expired | retry once, then `codex login` (from one session only) |
| `session_id: UNKNOWN`, exit 1 | the event stream did not confirm the thread | look at `events.jsonl` in `out_dir` |
| `compactions: unknown` | the thread log was not found | check `CODEX_HOME` and permissions; the thread may still be alive |
| exit 130 / 143 | the wrapper was stopped by a signal | codex is stopped and the thread is free, `resume` works - unless the summary says `NOT confirmed` (see below) |
| `terminal tN ended without a result ...; no codex process of this call is left` | the Herdr terminal was killed or the worker crashed (see `terminal (tail)`) | the lock is free; if codex could edit files, check the workspace, then `resume` |
| `... the end of the call is NOT confirmed` | codex, the worker or Herdr could not be confirmed gone | wait until the listed pids are gone (`ps -p`, `hc ls`); do not call the thread meanwhile |
| `warning: Herdr did not start the codex terminal` | `hc run` refused, hung or answered garbage, and no worker took the job | nothing: the call ran directly |
| `Herdr's answer to hc run was unclear ... a worker took the call` | the launch reply was lost but the worker started | find the `codex-...` terminal in `hc ls`, wait for it; `--no-herdr` bypasses Herdr next time |

A failed call does not by itself corrupt the thread. A new thread is needed when codex itself
says the session does not exist, when the model, directory or sandbox changes, or when after a
context compaction the thread keeps answering from lost details. The evidence must then be sent
again.

## Timeouts

The Claude Code Bash tool cuts a foreground command off after 10 minutes. Long reviews (xhigh,
big diffs) are run in the background with the wrapper's output redirected to a file, which is
read when the completion notification arrives. If the wrapper itself was killed with SIGKILL,
there is no summary: look in `out_dir`, which is printed first. The `MCP_TOOL_TIMEOUT` and
`CLAUDE_CODE_MCP_TOOL_IDLE_TIMEOUT` variables from the old package have no effect on this setup.

## Tests

`tests/run-fake-tests.sh [WRAPPER]` (default: `files/bin/codex-ask`) checks the Herdr and interrupt
edge cases on fakes only: `tests/fakes/` puts a fake `hc`, `codex` and `ps` first in PATH, with a
temporary HOME and CODEX_HOME - no Herdr core, no model call, nothing outside its temp directory.
13 checks run in parallel, about 90 s: a garbage `hc run` reply after the worker took the call, a
terminal name that belongs to another terminal (never killed), a terminal Herdr forgets (early or
late worker), a killed worker with a working and a broken `ps`, a worker that never starts, a
refused and a hanging `hc run`, BUSY without a terminal, a signal during launch. Each check asserts
the exit code, how many times codex ran, leftover control directories and the key output line.
The fakes do not cover what the sub-terminal shows (the `Screen` class): check that with a real
call inside Herdr and `hc read tN`.
Run it after any change to the wrapper (`KEEP=1` keeps the temp directory); it does not replace
the smoke test with the real codex, nor a live `hc kill` test in Herdr.

## Deliberately not included

- **`~/.codex/auth.json`** - personal, created by `codex login`.
- **A full `~/.codex/config.toml`** - it holds personal `projects` with trust levels and paths to
  application bundles. The package ships only an example.
- **codex plugins** - unrelated to the Claude Code integration.

## Distribution archive

Built from the committed state, without working files or `.DS_Store`:

```bash
git archive --prefix=codex-cli-integration/ -o ../codex-cli-integration-$(date +%F).zip HEAD
```
