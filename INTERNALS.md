# codex-ask internals

For whoever changes the wrapper: how it is built, what was verified and on which version, and
the decisions behind it. `README.md` is the short version for users and for Claude in a session.

## History: why a CLI wrapper and not MCP

The earlier package (`codex-mcp-integration`, 2026-09-07, tag `mcp-2026-09-07`) connected codex
as an MCP server (`codex mcp-server`). `codex-cli 0.155.1` (2026-09-22) removed that subcommand:
`codex mcp-server` falls through to the interactive TUI and dies with `stdin is not a terminal`,
and Claude Code reports `codex (CONNECTION_CLOSED)` at startup; restarting the session does not
help. `codex app-server` is a JSON-RPC
daemon with its own protocol and cannot be attached as an MCP server. Downgrading codex brings
`mcp-server` back, but older builds do not serve current models (that happened with `gpt-6-astra`
on 2026-09-05, and again with `gpt-6.3-astra`, which needs 0.177.3).

The old `PostToolUse` hook that looked for context compaction is gone too: it scanned every
codex session on the machine and could not tell whose thread it was. The wrapper knows its own
thread id and checks only its own part of the log. The "waiting for permission" hangs seen under
MCP do not happen on the CLI.

The rules file `~/.claude/codex-rules.md` lives outside `~/.claude/codex-cli/` because updating
the package moves that directory aside. It is loaded into every session, so it holds only what a
normal call needs; diagnostics live in `README.md`.

## One call, step by step

1. Creates a fresh directory per call (`codex-<time>-<pid>-<random suffix>`) and prints its path
   first - even if the wrapper is killed later, the results can still be found.
2. For `resume`, takes the thread lock (`~/.cache/codex-ask/locks/<id>.lock`). If it is busy,
   exits 75 at once without starting codex. Then records where the thread log currently ends.
3. Runs `codex exec --json` (or `codex exec resume --json`) with the prompt file on stdin; events
   go to `events.jsonl`, stderr to `stderr.log`, the final answer to `answer.md`. Every call gets
   `-c approval_policy="never"` (`README.md`, "Sandbox").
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


## The Herdr worker

When Herdr is used (`README.md`, "Inside Herdr"):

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
   an unlink. Exactly one of them succeeds, so a call never runs twice. `--no-notify`: Herdr does
   not type notes into the agent's input. No `--rm`: the finished terminal stays for inspection (`hc rm tN` removes it).
   No `--outlive-parent`: it ends when the Claude session's terminal ends.
4. The worker runs the same call as above, but keeps codex in its own process group (no new
   session), draws the screen (next section) from `events.jsonl`, records its pid and start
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

Rules that hold this together - keep them when changing the wrapper: a job is claimed by rename
and withdrawn by unlink, so a call never runs twice; the wrapper falls back to a direct run only
after a successful withdrawal; an end of a call that cannot be verified is reported as
`NOT confirmed`, never as an all-clear.

## The sub-terminal's screen

The sidebar lists a sub-terminal by its name, and a click opens its screen, so both must say
what the call is about without the parent session's context:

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
  searches, plan updates, errors. While codex works, the last line is redrawn every second: what
  it is doing now and for how long.
- **Result:** the same summary the caller gets. The answer is not repeated when it is the last
  message and that message is on screen whole.

All of this is the `Screen` class and is display only, and the caller's result never depends on
it. An error while the screen is built or its header is drawn is skipped (after a header error
the work log is still drawn); an error while events are drawn turns the display off, and the
summary is then printed plainly if the terminal still takes output. In every case the call goes
on.

The worker does not report an agent status (OSC 7501): a terminal that does becomes an agent of
its own in Herdr - counted in the Agents heading, shown on the rail, marked "done" when it
finishes - which is noise for a helper whose result goes to its parent.

The icon: Herdr picks it from the program that runs in the terminal, which here is Python (on
macOS the process is named `Python`, and Herdr's built-in interpreter list does not cover that
name). With `"interpreters": ["Python"]` in `programs.json` Herdr looks at the script's name, and
`"codex": {"match": ["codex-ask"]}` maps it to Codex. Checked on macOS, 2026-12-12; ordinary
Python scripts keep the Python icon. The setting is in `INSTALL.md`.

## Verified facts

Herdr, on hc 0.1.23:

- `hc kill` sends SIGHUP, then SIGTERM after about 0.5 s and SIGKILL after about 1 s, to the
  terminal's whole process group; a process in another session survives it.
- A sub-terminal ends when its parent's program ends, and it gets the Herdr core's environment,
  not the caller's.
- `hc wait` and `hc kill` exit 0 whatever happened; the result is in their JSON.
- A terminal name is free again once the terminal with it has finished, so the wrapper addresses
  terminals by address (`t1d`).

codex:

- Tool commands run in their own process groups and are not stopped when codex is signalled.
- `codex exec` has no `--no-daemon` option (Herdr starts interactive Codex with it); whether
  `exec` ever uses a shared daemon was not verified - in the tests each call had its own
  `codex exec` process tree.
- Resume settings: codex kept a thread's model, sandbox and effort on 0.155.1; on 0.169.1 a bare
  `codex exec resume` applies the `config.toml` defaults instead (2026-11-18). So the wrapper
  reads the thread's first `turn_context` from its rollout and passes the model (`-m`), sandbox
  (`-c sandbox_mode=...`, plus `sandbox_workspace_write.network_access`) and effort
  (`-c model_reasoning_effort=...`) back explicitly.
- Approvals: since 0.174 `exec` takes the approval policy from the config or the thread instead
  of forcing `never`. On 0.177.3, without `-c approval_policy="never"` a thread gets `on-request`
  and each call prints a warning to stderr.
- `-c`: deprecated since 0.175, restricted to legacy keys; the wrapper's four keys are accepted
  on 0.177.3 (2026-12-12).
- Models are listed per client version: `gpt-6.3-astra` was `not supported` and absent from
  `models_cache.json` on 0.169.1 and appeared with 0.177.3.
- Sandbox: `read-only` denies writes to the project and to `/tmp` and has no DNS (0.155.1,
  re-checked on 0.177.3); `workspace-write --network` lets `curl` get 200 (0.155.1).
- Parallel sessions (0.155.1): three separate threads ran concurrently without conflict; a bare
  `codex exec resume` on a thread in use is refused with `already has an active writer`, and the
  log stays intact. The ChatGPT plan quota and `auth.json` are shared by all sessions.
- Prompt cache (measured 2026-04-28): two fresh threads back to back took roughly twice the
  inference time of one shared thread.
- Profiles (0.155.1): `-p NAME` layers the file `$CODEX_HOME/NAME.config.toml`; the old `[profiles.*]`
  tables in `config.toml` are not what `-p` loads. The wrapper uses no profile.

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


## Not in the package

- `~/.codex/auth.json` - personal, created by `codex login`.
- A full `~/.codex/config.toml` - it holds personal `projects` with trust levels and paths to
  application bundles. The package ships only an example.
- codex plugins - unrelated to the Claude Code integration.

## Distribution archive

Built from the committed state, without working files or `.DS_Store`:

```bash
git archive --prefix=codex-cli-integration/ -o ../codex-cli-integration-$(date +%F).zip HEAD
```
