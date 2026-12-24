#!/bin/sh
# Runs one libprobe E2E test bundle: executables cross-built by libprobe's
# own CI, and the plan that says how to run them. No source is involved.
# POSIX sh: it runs on the Linux, macOS and Windows (Git Bash) runners and
# inside the FreeBSD, OpenBSD and NetBSD guests of external-e2e.yml.
#
# Usage:
#   libprobe-e2e-plan.sh check  <bundle>         refuse anything but plan.txt + bin/<file>
#   libprobe-e2e-plan.sh tests  <bundle>         every `run` line; all run, any failure fails
#   libprobe-e2e-plan.sh report <bundle> <json>  the `report` line, stdout into <json>
#
# A stage has E2E_STAGE_LIMIT_S seconds (600). Past them, `tests` prints where
# the stage is, stops it with its children, counts it as failed and goes on.
# Each stage leaves two lines, which external-e2e.yml's report job reads back:
#   BEGIN <stage> at <UTC time>
#   PASSED|FAILED|STOPPED <stage> (<why>, <n> s)
# and when the system could load none of the programs, one more at the end:
#   UNLOADABLE every program: <what the loader said of the first>
#
# Plan grammar, one stage per line, single spaces:
#   run    <stage> bin/<file> [args...]
#   report <stage> bin/<file>
# Arguments are restricted to [A-Za-z0-9_:.=-], so a line is never shell.
set -u

die() { echo "::error::$*" >&2; exit 1; }

check() {
  b=$1
  [ -f "$b/plan.txt" ] || die "bundle $b has no plan.txt"
  odd=$(find "$b" ! -type f ! -type d | head -n 1)
  [ -z "$odd" ] || die "bundle holds a non-regular file: $odd"
  odd=$(find "$b" -type f ! -path "$b/plan.txt" ! -path "$b/bin/*" | head -n 1)
  [ -z "$odd" ] || die "bundle holds something other than plan.txt and bin/: $odd"
  odd=$(find "$b/bin" -mindepth 1 -type d | head -n 1)
  [ -z "$odd" ] || die "bundle holds a directory under bin/: $odd"
  if grep -Ev '^(run|report) [a-z0-9._-]+ bin/[A-Za-z0-9._-]+( [A-Za-z0-9_:.=-]+)*$' "$b/plan.txt" >/dev/null; then
    die "plan.txt has a line out of grammar"
  fi
  while read -r _verb _stage bin _rest; do
    [ -f "$b/$bin" ] || die "plan names $bin, absent from the bundle"
  done < "$b/plan.txt"
  # Artifacts do not keep the mode bits.
  chmod +x "$b"/bin/*
  # Apple silicon runs nothing unsigned: ad-hoc sign what the cross linker left.
  if [ "$(uname -s)" = Darwin ]; then
    for f in "$b"/bin/*; do codesign -s - -f "$f" >/dev/null 2>&1 || true; done
  fi
  echo "bundle ok: $(grep -c . "$b/plan.txt") stage(s)"
}

on_windows() { case "$(uname -s)" in MINGW*|MSYS*|CYGWIN*) return 0 ;; *) return 1 ;; esac; }

# Process $1 and everything below it, one pid a line.
tree() {
  if on_windows; then
    # Git Bash's ps has no -o.
    for d in /proc/[0-9]*; do echo "${d#/proc/} $(cat "$d/ppid" 2>/dev/null)"; done
  else
    ps -A -o pid= -o ppid=
  fi | awk -v root="$1" '
    { kids[$2] = kids[$2] " " $1 }
    END {
      n = 1; todo[1] = root
      for (i = 1; i <= n; i++) {
        print todo[i]
        m = split(kids[todo[i]], k, " ")
        for (j = 1; j <= m; j++) if (k[j] != todo[i]) todo[++n] = k[j]
      }
    }'
}

# signal_group <name> <pid>: false when that process leads no group. Written
# twice, because busybox's kill takes no `--` and dash's wants it.
signal_group() { kill -s "$1" -- "-$2" 2>/dev/null || kill "-$1" "-$2" 2>/dev/null; }

# signal <name> <pid>...: the group the first pid leads, if it leads one, then
# each pid (a child may have left the group; some shells never make one).
signal() {
  sig=$1; shift
  signal_group "$sig" "$1"
  for p in "$@"; do kill -s "$sig" "$p" 2>/dev/null; done
}

# Kernel stacks are root's to read; a hosted runner has sudo, others are not asked.
as_root() { if [ "${GITHUB_ACTIONS:-}" = true ]; then sudo -n "$@" 2>/dev/null; else "$@" 2>/dev/null; fi; }

# Where the processes given are. Names only, never command lines or
# environments: the log is public.
show_where() {
  case "$(uname -s)" in
    Linux)
      for p in "$@"; do
        for t in "/proc/$p/task"/*; do
          [ -d "$t" ] || continue
          echo "process $p thread ${t##*/} ($(cat "$t/comm" 2>/dev/null)): waits in $(cat "$t/wchan" 2>/dev/null)"
          as_root cat "$t/stack"
        done
      done ;;
    Darwin)
      for p in "$@"; do
        echo "process $p ($(ps -o ucomm= -p "$p"))"
        sample "$p" 5 -file "$tmp/sample" >/dev/null 2>&1 && sed '/^Binary Images/,$d' "$tmp/sample" | head -n 400
      done ;;
    FreeBSD)
      for p in "$@"; do procstat -kk "$p"; done ;;
    MINGW*|MSYS*|CYGWIN*)
      ids=""
      for p in "$@"; do ids="$ids,$(cat "/proc/$p/winpid" 2>/dev/null)"; done
      powershell.exe -NoProfile -Command "
        Get-CimInstance Win32_Process | Sort-Object ProcessId |
          Format-Table ProcessId,ParentProcessId,ThreadCount,Name -AutoSize | Out-String -Width 160
        foreach (\$id in '$ids'.Split(',') | Where-Object { \$_ }) {
          \"threads of process \$id\"
          (Get-Process -Id \$id).Threads |
            Format-Table Id,ThreadState,WaitReason,TotalProcessorTime -AutoSize | Out-String -Width 160
        }" ;;
    # A line for each thread: a program can hang in any of them.
    OpenBSD)
      ps -A -H -o pid,tid,ppid,stat,wchan,ucomm ;;
    NetBSD)
      ps -A -s -o pid,lid,ppid,stat,wchan,ucomm ;;
    *)
      ps -A -o pid,ppid,stat,wchan,ucomm ;;
  esac
}

# show_where, given two minutes (PowerShell took 50 s on a Windows arm64 runner):
# what looks at a stuck process can get stuck too.
where_is() {
  show_where "$@" >"$tmp/where" 2>&1 </dev/null 4<&- &
  looker=$! s=0
  while [ "$s" -lt 120 ] && kill -0 "$looker" 2>/dev/null; do sleep 1; s=$((s + 1)); done
  if kill -0 "$looker" 2>/dev/null; then
    # shellcheck disable=SC2046 # one word per pid
    signal KILL $(tree "$looker")
    echo "(cut after 120 s)" >>"$tmp/where"
  fi
  head -n 1500 "$tmp/where"
}

# What the stage wrote since the last call: descriptor 4 keeps the place.
# Bounded, so that a stage that never stops writing cannot hold the loop.
show_output() { dd bs=65536 count=256 <&4 2>/dev/null; }

elapsed() { echo $(($(date +%s) - began)); }

# End the stage's unfinished line, if any: our own lines start at a margin.
margin() { [ -z "$(tail -c 1 "$tmp/out")" ] || { echo >>"$tmp/out"; show_output; }; }

# Stop the running stage and what it started. False when it survives even KILL.
stop_stage() {
  # Listed before the first signal: an orphan has no parent to be found by.
  all=$(tree "$pid")
  if on_windows; then
    # A native program's children are unknown to Git Bash; taskkill knows them.
    for p in $all; do
      w=$(cat "/proc/$p/winpid" 2>/dev/null) || continue
      MSYS_NO_PATHCONV=1 taskkill /F /T /PID "$w" >/dev/null 2>&1 </dev/null
    done
  fi
  # shellcheck disable=SC2086 # one word per pid
  signal TERM $all
  s=0
  while [ "$s" -lt "$grace" ] && kill -0 "$pid" 2>/dev/null; do sleep 1; s=$((s + 1)); done
  # Whatever became of the stage itself: a child may have ignored TERM.
  # shellcheck disable=SC2086
  signal KILL $all
  s=0
  while kill -0 "$pid" 2>/dev/null; do
    [ "$s" -lt 10 ] || return 1
    sleep 1; s=$((s + 1))
  done
}

# The step itself is being stopped: say in which stage, leave nothing behind.
interrupted() {
  trap '' HUP INT TERM
  if [ -n "$pid" ]; then
    show_output; margin
    echo "::endgroup::"; echo "STOPPED $stage (the step was stopped, $(elapsed) s)"
    # shellcheck disable=SC2046
    signal KILL $(tree "$pid")
  fi
  exit 143
}

# How a stage gets a process group of its own, to be stopped as one: job control
# (bash, ksh), else setsid where it exists, else nothing. Tried, not asked: some
# shells accept `set -m` without a terminal and then make no group.
find_leader() {
  set -m 2>/dev/null
  sleep 1 &
  probe=$!
  set +m 2>/dev/null
  if signal_group KILL "$probe"; then leader=shell; else leader=$(command -v setsid); fi
  kill -s KILL "$probe" 2>/dev/null; wait "$probe" 2>/dev/null
}

# run_stage <bundle> <bin> [args...]: sets rc, or why when it was stopped.
#
# The stage writes to a file this script copies out every second, never to the
# step's own output: a process it leaves behind would hold that open, and the
# step (or the guest's ssh session) would wait for it.
run_stage() {
  dir=$1 bin=$2; shift 2
  rc="" why=""
  : >"$tmp/out"; exec 4<"$tmp/out"
  began=$(date +%s)
  if [ "$leader" = shell ]; then set -m; lead=""; else lead=$leader; fi
  (cd "$dir" && exec ${lead:+"$lead"} "./$bin" "$@") >>"$tmp/out" 2>&1 </dev/null 4<&- &
  pid=$!
  set +m 2>/dev/null
  while kill -0 "$pid" 2>/dev/null; do
    show_output
    if [ "$(elapsed)" -ge "$limit" ]; then
      show_output; margin
      echo "LIMIT $stage: still running after $(elapsed) s. Where it is:"
      # shellcheck disable=SC2046
      where_is $(tree "$pid")
      why="limit of $limit s reached"
      stop_stage || why="$why, and it survives KILL"
      break
    fi
    sleep 1
  done
  if [ -z "$why" ]; then
    wait "$pid" 2>/dev/null; rc=$?
    if signal_group KILL "$pid"; then left=yes; else left=""; fi
  else
    left=""
  fi
  show_output; margin
  [ -z "$left" ] || echo "note: $stage left processes behind; they were stopped"
  pid=""
  exec 4<&-
}

# What the system's loader said, when the stage is a program it could not load:
# nothing of the program ran, so the loader's words are the first there are.
# OpenBSD; FreeBSD and NetBSD; Linux (glibc, musl); macOS; Windows (Git Bash).
loader_said() {
  head -n 3 "$tmp/out" | tr -d '\r' | grep -E \
    -e "^ld\.so: .*can't load library" \
    -e 'Shared object "[^"]*" not found' -e ': version [A-Z_0-9.]+ required by .* not (found|defined)' \
    -e "version .GLIBC[A-Z_0-9.]*' not found" -e 'error while loading shared libraries: ' \
    -e '^Error (loading shared library|relocating) ' \
    -e '^dyld(\[[0-9]+\])?: (Library not loaded|Symbol not found)' |
    head -n 1 | tr -cd 'A-Za-z0-9 _.,:/+()\042\047-' | cut -c 1-160
}

tests() {
  b=$1 failed="" n=0 pid="" unloaded=0 loader=""
  limit=${E2E_STAGE_LIMIT_S:-600} grace=${E2E_STAGE_GRACE_S:-10}
  case "$limit" in ''|*[!0-9]*) die "E2E_STAGE_LIMIT_S is not a number of seconds: $limit" ;; esac
  case "$grace" in ''|*[!0-9]*) die "E2E_STAGE_GRACE_S is not a number of seconds: $grace" ;; esac
  check "$b" >/dev/null
  # Before the traps: a child killed ahead of its exec would run them.
  find_leader
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/e2e-plan.XXXXXX") || die "no temporary directory"
  trap 'rm -rf "$tmp" 2>/dev/null' EXIT
  trap interrupted HUP INT TERM
  # One stage at a time, every one of them: a red stage must not hide the
  # next binary's result (cargo's --no-fail-fast, as before).
  while read -r verb stage bin args; do
    [ "$verb" = run ] || continue
    n=$((n + 1))
    echo "BEGIN $stage at $(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo "::group::$stage"
    # shellcheck disable=SC2086 # the arguments are the plan's words
    run_stage "$b" "$bin" $args
    echo "::endgroup::"
    if [ "$rc" = 0 ]; then
      echo "PASSED $stage (exit 0, $(elapsed) s)"
    else
      echo "FAILED $stage (${why:-exit $rc}, $(elapsed) s)"; failed="$failed $stage"
      said=$(loader_said)
      if [ -n "$said" ]; then unloaded=$((unloaded + 1)); loader=${loader:-$said}; fi
    fi
  done < "$b/plan.txt"
  [ "$n" -gt 0 ] || die "plan has no run stage"
  if [ "$unloaded" = "$n" ]; then
    echo "UNLOADABLE every program: $loader"
    die "this system can load no program of the bundle; was it linked for another release? $loader"
  fi
  [ -z "$failed" ] || die "failed stages:$failed"
  echo "every stage passed ($n)"
}

report() {
  b=$1 out=$2
  check "$b" >/dev/null
  case "$out" in /*) ;; *) out="$(pwd)/$out" ;; esac
  line=$(grep '^report ' "$b/plan.txt" | head -n 1)
  [ -n "$line" ] || die "plan has no report stage"
  # shellcheck disable=SC2086 # the plan line is split into its words on purpose
  set -- $line
  (cd "$b" && "./$3" </dev/null) > "$out"
}

case "${1:-}" in
  check) check "${2:?bundle}" ;;
  tests) tests "${2:?bundle}" ;;
  report) report "${2:?bundle}" "${3:?output}" ;;
  *) die "usage: $0 check|tests <bundle> | report <bundle> <json>" ;;
esac
