#!/bin/sh
# Self-test of libprobe-e2e-plan.sh's limits, with stand-in stages: one that
# never ends, one that ignores the first signal, one that leaves a child
# holding its output, a stage that fails, and a run that is stopped.
#
# Usage: libprobe-e2e-plan-selftest.sh [shell words...]
#   the shell to run the plan runner with (default: sh)
set -u

here=$(cd "$(dirname "$0")" && pwd)
[ $# -gt 0 ] || set -- sh
work=$(mktemp -d "${TMPDIR:-/tmp}/plan-selftest.XXXXXX") || exit 1
bad=0

windows=""
case "$(uname -s)" in MINGW*|MSYS*|CYGWIN*) windows=yes ;; esac

b=$work/bundle
mkdir -p "$b/bin"
# Every process a stand-in starts notes its pid here.
pids=$work/pids
: >"$pids"

stand_in() { { echo '#!/bin/sh'; echo "pids='$pids'"; cat; } >"$b/bin/$1"; }
stand_in ok <<'EOF'
echo "ok ran with $*"
EOF
stand_in fails <<'EOF'
echo "about to fail" >&2
exit 7
EOF
# The last line is unfinished, as a test harness leaves it.
stand_in hangs <<'EOF'
sleep 300 & echo $! >>"$pids"
echo $$ >>"$pids"
printf 'test one ... '
wait
EOF
stand_in stubborn <<'EOF'
trap '' TERM
(trap '' TERM; while :; do sleep 1; done) & echo $! >>"$pids"
echo $$ >>"$pids"
while :; do sleep 1; done
EOF
stand_in leaves <<'EOF'
sleep 300 & echo $! >>"$pids"
echo "left a child"
EOF
# A program that hangs in its second thread, where the process list is all there
# is to show it. Compiled there: no program of the base system is sure to have two.
threads=""
case "$(uname -s)" in OpenBSD|NetBSD) threads=yes ;; esac
if [ -n "$threads" ]; then
  cat >"$work/threads.c" <<'EOF'
#include <pthread.h>
#include <stdio.h>
#include <unistd.h>
static void *hang(void *arg) { for (;;) sleep(300); return arg; }
int main(void) {
  pthread_t second;
  FILE *pids = fopen("../pids", "a"), *mine = fopen("../threads.pid", "w");
  if (!pids || !mine || pthread_create(&second, NULL, hang, NULL)) return 1;
  fprintf(pids, "%ld\n", (long)getpid()); fclose(pids);
  fprintf(mine, "%ld\n", (long)getpid()); fclose(mine);
  return pthread_join(second, NULL);
}
EOF
  cc -pthread -o "$b/bin/threads" "$work/threads.c" || { echo "::error::no program of two threads could be made"; exit 1; }
fi
if [ -n "$windows" ]; then
  # A native program under the stage: Git Bash's signals do not reach its children.
  stand_in native <<'EOF'
echo $$ >>"$pids"
exec powershell.exe -NoProfile -Command "Start-Process -NoNewWindow -Wait powershell.exe '-NoProfile -Command Start-Sleep 300'"
EOF
fi

say() { echo "$1: $2"; [ "$1" = ok ] || bad=$((bad + 1)); }
has() { if grep -Eq "$2" "$work/log"; then say ok "$1"; else say BAD "$1 (no line '$2')"; fi; }
# Gone, or a zombie nobody has collected yet.
gone() {
  s=0
  while [ "$s" -lt 10 ]; do
    alive=""
    while read -r p; do
      kill -0 "$p" 2>/dev/null || continue
      if [ -z "$windows" ]; then case "$(ps -o stat= -p "$p")" in ''|Z*) continue ;; esac; fi
      alive="$alive $p"
    done <"$pids"
    [ -n "$alive" ] || { say ok "$1"; return; }
    sleep 1; s=$((s + 1))
  done
  say BAD "$1 (alive:$alive)"
  for p in $alive; do kill -9 "$p" 2>/dev/null; done
}

# --- every kind of stage in one plan ---------------------------------------
{
  echo "run first bin/ok --a=1 b"
  echo "run hangs bin/hangs"
  echo "run stubborn bin/stubborn"
  [ -z "$windows" ] || echo "run native bin/native"
  [ -z "$threads" ] || echo "run threads bin/threads"
  echo "run leaves bin/leaves"
  echo "run fails bin/fails"
  echo "run last bin/ok"
} >"$b/plan.txt"
expected=" hangs stubborn"; [ -z "$windows" ] || expected="$expected native"
[ -z "$threads" ] || expected="$expected threads"
expected="$expected fails"
start=$(date +%s)
# Through a pipe: a process left holding the output would hold this cat too,
# for the 300 s it sleeps.
{ E2E_STAGE_LIMIT_S=3 E2E_STAGE_GRACE_S=2 "$@" "$here/libprobe-e2e-plan.sh" tests "$b" 2>&1; echo "rc=$?"; } | cat >"$work/log"
took=$(($(date +%s) - start))
sed 's/^/    /; s/^    ::/    :/' "$work/log"

has "a stage begins with its time" '^BEGIN first at 20[0-9-]+T[0-9:]+Z$'
has "its arguments and output arrive" '^ok ran with --a=1 b$'
has "a passing stage" '^PASSED first \(exit 0, [0-9]+ s\)$'
has "a stage that never ends is announced on a line of its own" '^LIMIT hangs: still running after [0-9]+ s'
has "and counts as failed" '^FAILED hangs \(limit of 3 s reached, [0-9]+ s\)$'
has "a stage that ignores the first signal" '^FAILED stubborn \(limit of 3 s reached, [0-9]+ s\)$'
has "a stage that leaves a child behind passes" '^PASSED leaves \(exit 0, [0-9]+ s\)$'
has "stderr is kept" '^about to fail$'
has "an exit code is kept" '^FAILED fails \(exit 7, [0-9]+ s\)$'
has "the stage after them runs" '^PASSED last '
has "the failed stages are named" "^::error::failed stages:$expected\$"
has "the run fails" '^rc=1$'
case "$(uname -s)" in
  Linux) has "where it is: Linux" '^process [0-9]+ thread [0-9]+ \(.*\): waits in ' ;;
  Darwin) has "where it is: macOS" '^Call graph:' ;;
  FreeBSD) has "where it is: FreeBSD" 'mi_switch|KSTACK' ;;
  MINGW*|MSYS*) has "where it is: Windows" '^threads of process [0-9]+'; has "the thread states" 'WaitReason' ;;
  *) has "where it is: the process list" 'WCHAN' ;;
esac
if [ -n "$threads" ]; then
  # Its lines give each thread's number, after the process's.
  n=$(awk -v pid="$(cat "$work/threads.pid")" '$1 == pid && $2 > 0 && !seen[$2]++ { n++ } END { print n + 0 }' "$work/log")
  if [ "$n" -ge 2 ]; then say ok "where it is: each thread of a program ($n)"; else say BAD "the process list shows $n thread(s) of a program of two"; fi
fi
if [ "$took" -lt 280 ]; then say ok "nothing waited for a process left behind ($took s)"; else say BAD "took $took s"; fi
if grep -q '^note: leaves left processes behind' "$work/log"; then
  gone "every process of every stage is stopped"
else
  # A shell with neither job control nor setsid cannot name an orphan.
  echo "note: no process group in this shell; the child of 'leaves' is not looked for"
  sed '$d' "$pids" >"$pids.but-last"; tail -n 1 "$pids" >"$pids.orphan"
  mv "$pids.but-last" "$pids"
  gone "every process of the stages past their limit is stopped"
  kill -9 "$(cat "$pids.orphan")" 2>/dev/null
fi
if [ -n "$windows" ]; then
  # shellcheck disable=SC2016 # PowerShell's own variable
  n=$(powershell.exe -NoProfile -Command '@(Get-CimInstance Win32_Process -Filter "Name=''powershell.exe''" | Where-Object { $_.CommandLine -like "*Start-Sleep 300*" -and $_.ProcessId -ne $PID }).Count' | tr -d '\r')
  if [ "$n" = 0 ]; then say ok "the native stage and its child are gone"; else say BAD "native processes left: $n"; fi
fi

# --- no program can be loaded -------------------------------------------------
stand_in unloaded <<'EOF'
echo "ld.so: unloaded: can't load library 'libc.so.104.0'" >&2
exit 137
EOF
printf 'run one bin/unloaded\nrun two bin/unloaded\n' >"$b/plan.txt"
"$@" "$here/libprobe-e2e-plan.sh" tests "$b" >"$work/log" 2>&1; echo "rc=$?" >>"$work/log"
has "a bundle nothing of which can be loaded" "^UNLOADABLE every program: ld\.so: unloaded: can't load library 'libc\.so\.104\.0'\$"
has "says so once" '^::error::this system can load no program of the bundle'
has "and fails" '^rc=1$'
echo "run three bin/fails" >>"$b/plan.txt"
"$@" "$here/libprobe-e2e-plan.sh" tests "$b" >"$work/log" 2>&1
if grep -q '^UNLOADABLE' "$work/log"; then say BAD "one program that ran is enough to take the line back"; else say ok "not when one program ran"; fi

# --- all green -------------------------------------------------------------
echo "run only bin/ok" >"$b/plan.txt"
"$@" "$here/libprobe-e2e-plan.sh" tests "$b" >"$work/log" 2>&1; echo "rc=$?" >>"$work/log"
has "a green plan" '^every stage passed \(1\)$'
has "exits 0" '^rc=0$'

# --- the step is stopped ----------------------------------------------------
: >"$pids"
echo "run hangs bin/hangs" >"$b/plan.txt"
"$@" "$here/libprobe-e2e-plan.sh" tests "$b" >"$work/log" 2>&1 &
runner=$!
s=0
while [ "$s" -lt 20 ] && [ "$(grep -c . "$pids")" -lt 2 ]; do sleep 1; s=$((s + 1)); done
kill -s TERM "$runner"; wait "$runner" 2>/dev/null
has "a stopped step says in which stage" '^STOPPED hangs \(the step was stopped, [0-9]+ s\)$'
gone "and leaves nothing behind"

E2E_STAGE_LIMIT_S=ten "$@" "$here/libprobe-e2e-plan.sh" tests "$b" >"$work/log" 2>&1
has "a limit that is no number is refused" '^::error::E2E_STAGE_LIMIT_S is not'

rm -rf "$work" 2>/dev/null
[ "$bad" = 0 ] || { echo "::error::$bad check(s) failed with: $*"; exit 1; }
echo "every check passed with: $*"
