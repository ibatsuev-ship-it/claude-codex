#!/bin/bash
# Edge-case tests for codex-ask's Herdr mode and interrupts, on fakes only: fake `hc`, `codex`
# and `ps` (tests/fakes) first in PATH, a temporary HOME and CODEX_HOME. No real Herdr core,
# no model call, nothing outside the temp directory is touched. All cases run in parallel
# (which also exercises concurrent calls); takes about 90 s because of the 60 s startup limit.
#
#   tests/run-fake-tests.sh [WRAPPER]   default: files/bin/codex-ask next to this directory
#
# Exit 0 when every case passes. KEEP=1 keeps the temp directory for inspection.
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
WRAPPER=${1:-$HERE/../files/bin/codex-ask}
PY=$(command -v python3) || { echo "python3 not found"; exit 2; }
ROOT=$(mktemp -d "${TMPDIR:-/tmp}/codex-ask-tests.XXXXXX")
mkdir -p "$ROOT/work" "$ROOT/codexhome"
echo question > "$ROOT/work/p.md"
touch "$ROOT/fake.sock"
SID=00000000-0000-0000-0000-000000000000
FAILS=0

pause() { "$PY" -c "import time; time.sleep($1)"; }

# start NAME [VAR=value ...]  - runs the wrapper in the background; RESUME=1 in VARS resumes $SID
start() {
  local name=$1; shift
  local C=$ROOT/$name
  mkdir -p "$C/state" "$C/home"
  : > "$C/state/kills"; : > "$C/state/hc_calls"
  local call=(new --dir "$ROOT/work" "$ROOT/work/p.md")
  case " $* " in *" RESUME=1 "*) call=(resume "$SID" --dir "$ROOT/work" "$ROOT/work/p.md");; esac
  env -i HOME="$C/home" PATH="$HERE/fakes:$(dirname "$PY"):/usr/bin:/bin" CODEX_HOME="$ROOT/codexhome" \
      HC_TERMINAL_SOCKET="$ROOT/fake.sock" FAKE_STATE="$C/state" "$@" \
      "$PY" -I "$WRAPPER" "${call[@]}" > "$C/out.txt" 2>&1 &
  echo $! > "$C/outer.pid"
}

# kill_worker NAME [ps-broken]  - SIGKILL the worker's process group mid-call (like a closed terminal)
kill_worker() {
  local C=$ROOT/$1
  for _ in $(seq 1 100); do [ -s "$C/state/codex_calls" ] && break; pause 0.2; done
  pause 1
  local pid
  pid=$("$PY" -c "import json; print(json.load(open('$C/state/hc.json'))['t9']['pid'])")
  [ "${2:-}" = ps-broken ] && touch "$C/state/ps_broken"
  kill -9 -- "-$pid"
}

# check NAME RC CODEX_CALLS RUNS_LEFT TEXT
check() {
  local name=$1 want_rc=$2 want_calls=$3 want_left=$4 text=$5 C=$ROOT/$1 bad=""
  wait "$(cat "$C/outer.pid")"; local rc=$?
  local calls left
  calls=$( [ -f "$C/state/codex_calls" ] && wc -l < "$C/state/codex_calls" | tr -d ' ' || echo 0)
  left=$(ls "$C/home/.cache/codex-ask/runs" 2>/dev/null | wc -l | tr -d ' ')
  [ "$rc" = "$want_rc" ] || bad="$bad rc=$rc(want $want_rc)"
  [ "$calls" = "$want_calls" ] || bad="$bad codex_calls=$calls(want $want_calls)"
  [ "$left" = "$want_left" ] || bad="$bad runs_left=$left(want $want_left)"
  grep -q '^t8$' "$C/state/kills" && bad="$bad killed-foreign-terminal-t8"
  grep -qF -- "$text" "$C/out.txt" || bad="$bad missing-text[$text]"
  if [ -z "$bad" ]; then echo "PASS $name"; else echo "FAIL $name:$bad"; sed 's/^/     /' "$C/out.txt"; FAILS=$((FAILS+1)); fi
}

# --- launch every case ---------------------------------------------------------------
start A-garbage-worker-wins   FAKE_HC_MODE=garbage
start B-reused-name           FAKE_HC_MODE=reused-name
start C-killed-ps-broken      FAKE_HC_MODE=normal FAKE_CODEX_SLEEP=40
start D-killed-ps-ok          FAKE_HC_MODE=normal FAKE_CODEX_SLEEP=40
start E1-vanish-late-worker   FAKE_HC_MODE=vanish-late FAKE_LATE=4
start E2-vanish-while-running FAKE_HC_MODE=vanish FAKE_CODEX_SLEEP=5
start F-unknown-terminal-killed-ps-broken FAKE_HC_MODE=reused-name FAKE_CODEX_SLEEP=40
start G-worker-never-starts   FAKE_HC_MODE=vanish-late FAKE_LATE=75
start H-refused               FAKE_HC_MODE=refuse
start I-hc-run-hangs          FAKE_HC_MODE=hang
start K-signal-during-launch  FAKE_HC_MODE=hang
mkdir -p "$ROOT/J-busy/home/.cache/codex-ask/locks"
"$PY" -c "import fcntl, sys, time; fh = open(sys.argv[1], 'a'); fcntl.flock(fh, fcntl.LOCK_EX); time.sleep(30)" \
  "$ROOT/J-busy/home/.cache/codex-ask/locks/$SID.lock" & HOLDER=$!
pause 0.5
start J-busy RESUME=1 FAKE_HC_MODE=normal

kill_worker C-killed-ps-broken ps-broken &
kill_worker D-killed-ps-ok &
kill_worker F-unknown-terminal-killed-ps-broken ps-broken &
(pause 3; kill -TERM "$(cat "$ROOT/K-signal-during-launch/outer.pid")") &

# --- verdicts --------------------------------------------------------------------------
check A-garbage-worker-wins   0 1 0 "fake-answer"
check B-reused-name           0 1 0 "following the worker itself"
check C-killed-ps-broken      1 1 1 "NOT confirmed: could not list processes"
check D-killed-ps-ok          1 1 0 "no codex process of this call is left"
check E1-vanish-late-worker   0 1 0 "no longer knows terminal t9"
check E2-vanish-while-running 0 1 0 "fake-answer"
check F-unknown-terminal-killed-ps-broken 1 1 1 "NOT confirmed"
check H-refused               0 1 0 "fake refusal"
check I-hc-run-hangs          0 1 0 "did not answer in 30 s"
check J-busy                  75 0 0 "BUSY"
grep -q '^run' "$ROOT/J-busy/state/hc_calls" && { echo "FAIL J-busy: a terminal was opened"; FAILS=$((FAILS+1)); }
kill "$HOLDER" 2>/dev/null
check K-signal-during-launch  143 0 0 "nothing ran"
check G-worker-never-starts   1 0 0 "did not start within 60 s; nothing ran"
for _ in $(seq 1 40); do grep -q "withdrew" "$ROOT/G-worker-never-starts/state/worker.log" 2>/dev/null && break; pause 1; done
grep -q "withdrew" "$ROOT/G-worker-never-starts/state/worker.log" 2>/dev/null \
  && echo "PASS G-late-worker-ran-nothing" || { echo "FAIL G: the late worker did not report the withdrawal"; FAILS=$((FAILS+1)); }

wait
if pgrep -f "$HERE/fakes/codex" >/dev/null; then echo "FAIL leftovers: fake codex still running"; FAILS=$((FAILS+1)); fi
[ "${KEEP:-}" = 1 ] && echo "kept: $ROOT" || rm -rf "$ROOT"
echo "$([ $FAILS = 0 ] && echo ALL PASSED || echo "$FAILS FAILED")"
exit $((FAILS > 0))
