# codex in Claude Code through the CLI

A setup in which Claude Code asks **codex** (OpenAI) while it works: a second opinion on code,
a check of its reasoning, two models arguing over one diff. The typical request: "does codex
agree?".

codex is run as an ordinary program through the wrapper `codex-ask`; there is no MCP server
(codex removed `codex mcp-server` in 0.155.1; the old MCP package is under the tag
`mcp-2026-09-07`). Installation is in `INSTALL.md`. This file says how the link works and what to
do when a call fails; `INTERNALS.md` holds the design details and the verified facts for whoever
changes the wrapper.

## How it works

| Component | Where | Purpose |
|---|---|---|
| `codex` CLI | in PATH (`npm i -g @openai/codex` or brew) | the Codex client itself |
| auth | `~/.codex/auth.json` | ChatGPT plan, `codex login` |
| codex config | `~/.codex/config.toml` | default model and reasoning effort |
| wrapper | `~/.claude/bin/codex-ask` | runs codex, captures the thread id, checks for context compaction |
| rules | `~/.claude/codex-rules.md`, imported from `~/.claude/CLAUDE.md` | how Claude calls the wrapper: model and thread discipline |
| Herdr (optional) | `hc` in PATH, `HC_TERMINAL_SOCKET` set | each call runs in a Herdr sub-terminal |

```
codex-ask new    [--dir D] [--sandbox read-only|workspace-write|danger-full-access] [--network] [--effort E] [--model M] [--out P] [--title T] [--no-herdr] PROMPT
codex-ask resume SESSION [--dir D] [--out P] [--title T] [--no-herdr] PROMPT
```

- Each call gets its own directory, printed first as `out_dir`: `events.jsonl`, `stderr.log`,
  `answer.md`. Even if the wrapper is killed, the results can be found there.
- `resume` takes a per-thread lock; a second call on the same thread exits 75 (`BUSY`) at once.
- After codex exits, the wrapper checks that the events name exactly the expected thread and
  scans this call's part of the thread log for context compactions.
- A signal to the wrapper stops codex and the commands codex started.
- Exit status: codex's own; 75 - thread busy; 128+N - stopped by signal N; 1 - codex exited 0 but
  the turn did not complete or the thread was not identified.

```
out_dir: /tmp/.../codex-20261212T104243-60254-f73209
session_id: 00000000-0000-0000-0000-000000000000
status: ok (exit 0)
usage: input 29211 (cached 24320), output 11, reasoning 0
compactions: none
----- answer -----
...
```

## Inside Herdr

When `HC_TERMINAL_SOCKET` is set, its socket exists and `hc` is in PATH, the call runs in a Herdr
sub-terminal of the calling agent and the wrapper prints `herdr: codex runs in terminal tN`.
`--no-herdr` or `CODEX_ASK_HERDR=0` runs codex directly; so does a refusal of Herdr to start the
terminal (with a `warning:`). The summary, answer and exit codes are the same either way.

The terminal is named `codex-<slug>-<4 hex>`, the slug being a short Latin form of `--title` (else
of the prompt's first line), and shows who asked, the thread, model and sandbox, the prompt, every command and message of codex as
it works, a live "doing now" line, and the result. Ending the terminal (`hc kill tN`, the sidebar)
stops codex. A finished terminal stays for inspection until `hc rm tN`. The screen is display
only: the caller's result never depends on it. For the Codex icon in the sidebar see
`INTERNALS.md`, "The sub-terminal's screen" (the setting itself is also in the repository's
`INSTALL.md`).

## The model is explicit

The model is pinned in `~/.codex/config.toml` and built into the wrapper (`DEFAULT_MODEL`). The
identifier is the **slug** from `~/.codex/models_cache.json`, not the display name: "GPT-6.3-Astra"
is `gpt-6.3-astra`.

On `resume` the caller cannot set a model, sandbox or effort: the wrapper reads the ones the
thread was created with from its log and passes them back to codex, which would otherwise apply
the `config.toml` defaults. If the log cannot be read, a `warning:` says which settings fell back.

Fallback: on `'<model>' is not supported when using Codex with a ChatGPT account`, retry once on a
fresh thread; if it is refused again, start a new thread with `codex-ask new --model <fallback>`
and tell the user that the primary model is broken. The fallback slug is the one named in
`~/.claude/codex-rules.md`, chosen at install time (skill step 4). If the rules name no fallback, there is none: report the refusal and
stop - do not pick another model on your own. The fallback is never a default.

The wrapper passes four settings to codex with `-c`: `approval_policy`, `model_reasoning_effort`,
`sandbox_mode` and `sandbox_workspace_write.network_access`. `-c` is deprecated since codex 0.175
and accepts only a fixed list of legacy keys; all four are accepted on 0.177.3. If a later codex
drops one, each call that passes it fails at once with `unknown configuration field`
(`approval_policy` goes with every call, the others with `resume`, `--effort` and `--network`),
and the wrapper must pass that setting another way (`codex exec resume` has no dedicated flags
for them today).

## One thread per task flow

The OpenAI prompt cache matches request prefixes. Continuing a thread keeps the earlier
conversation as an identical prefix; a new thread sends the project context again - in a
measurement, two fresh threads took about twice the inference time of one shared thread. A cache
hit is never guaranteed, but there is no reason to lose it where it can be kept.

## Sandbox

- `exec` never asks for approval: the wrapper passes `approval_policy="never"` on every call, and
  anything the sandbox does not allow is refused immediately.
- `read-only` (the wrapper default): codex's commands cannot write anywhere, the project and
  `/tmp` included, and have no network (DNS does not resolve). Re-checked on 0.177.3.
- `workspace-write --network`: writes inside the run directory, plus temp and any configured
  writable roots, and network access. For network without write access to the project, run with
  `--dir` set to a temporary directory outside the project.
- The codex client itself writes outside the sandbox: the session log, auth refresh and, for git
  repositories, trust entries in `~/.codex/config.toml`.

## Failure modes

| Message | What it is | What to do |
|---|---|---|
| `codex (CONNECTION_CLOSED)` at Claude Code startup | an MCP entry from the old package is still registered | say "fix codex": the skill removes it |
| `stdin is not a terminal` | a codex subcommand that does not exist (e.g. `mcp-server`) | check `codex --help` |
| `status: FAILED (exit 75)`, `BUSY` | the thread is in use by another call | wait; do not start a second one |
| `already has an active writer` | a bare `codex exec resume` hit a thread that is in use | same as `BUSY`; go through the wrapper |
| `'<model>' is not supported when using Codex with a ChatGPT account` | wrong slug, or the plan's model list changed | check the slug; if still refused, the fallback procedure above |
| `The '<model>' model requires a newer version of Codex` | the CLI is older than the model | update codex |
| a newly released model is `not supported` and is missing from `~/.codex/models_cache.json` | the CLI is older than the model: the server lists models per client version (`gpt-6.3-astra` appeared only with 0.177.3) | update codex - when no codex call is running (`pgrep -fl 'codex exec'`) - then probe the model again |
| `unknown configuration field ... for -c/--config` | this codex no longer accepts one of the wrapper's `-c` keys | see "The model is explicit" |
| `WARNING: This thread is configured to ask a human for approval` in `stderr.log` | the thread was created or continued without `approval_policy="never"` (a bare `codex exec`, or a wrapper older than 2026-12-12) | harmless for a read-only review; the current wrapper sets the policy on every call |
| `Your access token could not be refreshed…` | auth expired | retry once, then `codex login` (from one session only) |
| `session_id: UNKNOWN`, exit 1 | the event stream did not confirm the thread | look at `events.jsonl` in `out_dir` |
| `compactions: unknown` | the thread log was not found | check `CODEX_HOME` and permissions; the thread may still be alive |
| exit 130 / 143 | the wrapper was stopped by a signal | codex is stopped and the thread is free, `resume` works - unless the summary says `NOT confirmed` (see below the table) |
| `terminal tN ended without a result ...; no codex process of this call is left` | the Herdr terminal was killed or the worker crashed (see `terminal (tail)`) | the lock is free; if codex could edit files, check the workspace, then `resume` |
| `... the end of the call is NOT confirmed` | codex, the worker or Herdr could not be confirmed gone | wait until the listed pids are gone (`ps -p`, `hc ls`); do not call the thread meanwhile |
| `warning: Herdr did not start the codex terminal` | `hc run` refused, hung or answered garbage, and no worker took the job | nothing: the call ran directly |
| `Herdr's answer to hc run was unclear ... a worker took the call` | the launch reply was lost but the worker started | find the `codex-...` terminal in `hc ls`, wait for it; `--no-herdr` bypasses Herdr next time |

`NOT confirmed` means the wrapper could not prove that codex, its worker and the thread lock are
gone; calling the thread again could put two writers on it. The message lists the pids it knows.
If it lists none, find the call by its answer file - `pgrep -fl '<out_dir>/answer.md'` shows the
codex processes of exactly this call; a terminal's name does not identify it (names are reused).

## Timeouts

The Claude Code Bash tool cuts a foreground command off after 10 minutes. Long reviews (xhigh,
big diffs) are run in the background with the wrapper's output redirected to a file, which is
read when the completion notification arrives. If the wrapper itself was killed with SIGKILL,
there is no summary: look in `out_dir`, which is printed first. The `MCP_TOOL_TIMEOUT` and
`CLAUDE_CODE_MCP_TOOL_IDLE_TIMEOUT` variables from the old MCP package have no effect here.
