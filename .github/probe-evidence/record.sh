#!/bin/sh
# Records, on the system it runs on, what the agent's probe says and what the
# system itself says just before and just after. It judges nothing: a later
# reader compares. CLAUDE.md beside this file has the layout of the output.
#
# usage: record.sh <binary> <output-directory> <leg>
#
# Environment (all optional):
#   PE_SLOW=1   an emulated guest: longer limits (see "Time" below)
#
# POSIX sh, base system only: nothing is installed, nothing is fetched. Exits 0
# whatever happens to a command: recording is advisory.
#
# Never add a command that prints an environment (`env`, `set`, `ps e`,
# `procstat -e`, `pargs -e`, /proc/*/environ, `launchctl export`).
# shellcheck disable=SC2329 # the tables are called by the system's name
set -u

bin="${1:?binary}" out="${2:?output directory}" leg="${3:?leg}"
umask 022
case "$bin" in /*) ;; *) bin="$(pwd)/$bin" ;; esac

# The agent runs with the PATH the leg gave; the system's commands with one that
# reaches every sbin, and NixOS's only bin.
agent_path="$PATH"
PATH="$PATH:/usr/bin:/bin:/usr/sbin:/sbin:/usr/local/sbin:/usr/local/bin:/run/current-system/sw/bin"
LC_ALL=C
os="$(uname -s)"
case "$os" in
  # xpg4 before the historical awk, id and grep, which lack POSIX options.
  SunOS) PATH="/usr/xpg4/bin:$PATH:/usr/gnu/bin"; [ "$(uname -o 2>/dev/null)" = illumos ] && os=illumos || os=Solaris ;;
esac
export PATH LC_ALL

mkdir -p "$out" && out="$(cd "$out" && pwd)" || exit 0
tmp="$(mktemp -d /tmp/probe-evidence.XXXXXX)" || { echo "::warning::probe evidence: no temporary directory"; exit 0; }
trap 'rm -rf "$tmp"' EXIT

# --- Time --------------------------------------------------------------------
# Every command has a limit, and the whole recording has one: past it, what is
# left is recorded as not run. The steps run in order of value, so that only the
# least useful ones can be left. One --probe takes 1 s on most systems and over
# 30 s on an Intel Mac.
if [ "${PE_SLOW:-0}" = 1 ]; then cmd_limit=30 agent_limit=90 total=300; else cmd_limit=10 agent_limit=60 total=180; fi
now() { date +%s; }
deadline=$(($(now) + total))
took=0 # seconds the last document took; a first one also fills the system's caches
# allowed <seconds>: that, or what is left when it is less.
allowed() {
  left=$((deadline - $(now)))
  if [ "$left" -lt "$1" ]; then echo "$left"; else echo "$1"; fi
}
# room <step>: is there time for one more run of the agent? Says so when not.
room() {
  left="$(allowed "$total")"
  [ "$left" -lt $((took + 5)) ] || return 0
  note "$1" "not run: $left s left, the last document took $took s"
  return 1
}

cat > "$tmp/limit.pl" <<'EOF'
# macOS has no timeout(1). Kills the command's whole process group.
$limit = shift; $pid = fork;
if (!$pid) { setpgrp(0, 0); exec @ARGV; exit 127 }
$SIG{ALRM} = sub { kill 'KILL', -$pid }; alarm $limit; waitpid($pid, 0);
exit($? & 127 ? 128 + ($? & 127) : $? >> 8);
EOF
if timeout -s KILL 5 true 2>/dev/null; then limiter=timeout
elif perl -e 1 2>/dev/null; then limiter=perl
else limiter="sh"; fi

# limited <seconds> <command string>
limited() {
  case "$limiter" in
    timeout) timeout -s KILL "$1" sh -c "$2" ;;
    perl) perl "$tmp/limit.pl" "$1" sh -c "$2" ;;
    sh) limited_sh "$1" "$2" ;;
  esac
}

# NetBSD 10 has neither: a watcher kills the command and its children (pkill is
# in that base), and ends with the command.
limited_sh() {
  sh -c "$2" &
  _cmd=$!
  (
    sleep "$1" &
    _nap=$!
    trap 'kill "$_nap" 2>/dev/null; exit 0' TERM
    wait "$_nap"
    pkill -9 -P "$_cmd"
    kill -9 "$_cmd"
  ) > /dev/null 2>&1 &
  _watcher=$!
  wait "$_cmd"
  _rc=$?
  kill "$_watcher" 2>/dev/null
  wait "$_watcher" 2>/dev/null
  return "$_rc"
}

# BusyBox's timeout leaves its watcher asleep until the limit, long after the
# command is done: dozens of processes the probe would count. Ours are ended
# after each command.
# Asked by its help text: a BusyBox shell may run the applet with no file at all.
case "$(timeout --help 2>&1)" in *BusyBox*) watchers=1 ;; *) watchers=0 ;; esac
end_watchers() {
  [ "$watchers" = 1 ] || return 0
  # shellcheck disable=SC2013 # one path a word
  for w in $(grep -lx timeout /proc/[0-9]*/comm 2>/dev/null); do
    w="${w%/comm}"
    case "$(tr '\0' ' ' 2>/dev/null < "$w/cmdline")" in "timeout -s KILL "*) kill -9 "${w#/proc/}" 2>/dev/null ;; esac
  done
}

# --- Helpers -----------------------------------------------------------------
# What ntp_adjtime(2) says to a caller that changes nothing, where the base has
# no ntptime(8): its raw members, as the C library's struct timex names them.
cat > "$tmp/adjtime.pl" <<'EOF'
use Config;
if ($^O eq 'linux') {
  $nr = {x86_64 => 159, aarch64 => 171}->{(split /-/, $Config{archname})[0]} or die "no syscall number for $Config{archname}\n";
  @names = qw(modes offset freq maxerror esterror status constant precision tolerance sec usec tick ppsfreq jitter shift stabil jitcnt calcnt errcnt stbcnt tai);
  $shape = 'I x4 q4 i x4 q3 q2 q q2 i x4 q5 i';
} else {
  # illumos and Solaris: every member has 32 bits.
  $nr = 249;
  @names = qw(modes offset freq maxerror esterror status constant precision tolerance ppsfreq jitter shift stabil jitcnt calcnt errcnt stbcnt);
  $shape = 'I i16';
}
$timex = "\0" x 256;
$state = syscall($nr, $timex);
die "ntp_adjtime: $!\n" if $state < 0;
print "state: $state\n";
@values = unpack $shape, $timex;
print "$names[$_]: $values[$_]\n" for 0 .. $#names;
EOF
cat > "$tmp/adjtime.py" <<'EOF'
import ctypes, os, struct
libc = ctypes.CDLL(None, use_errno=True)
timex = ctypes.create_string_buffer(256)
state = libc.adjtimex(timex)
if state < 0:
    raise SystemExit("adjtimex: " + os.strerror(ctypes.get_errno()))
print("state:", state)
names = "modes offset freq maxerror esterror status constant precision tolerance sec usec tick ppsfreq jitter shift stabil jitcnt calcnt errcnt stbcnt tai"
for name, value in zip(names.split(), struct.unpack_from("I4x4qi4x3q2qq2qi4x5qi", timex.raw)):
    print(name + ":", value)
EOF
# No command of macOS prints the processors' ticks, nor ntp_adjtime(2). Its
# runners carry a C compiler.
if [ "$os" = Darwin ]; then
  cat > "$tmp/native.c" <<'EOF'
#include <mach/mach.h>
#include <stdio.h>
#include <string.h>
#include <sys/timex.h>
int main(int argc, char **argv) {
  if (argc > 1 && !strcmp(argv[1], "ticks")) {
    natural_t n; processor_cpu_load_info_t cpu; mach_msg_type_number_t count;
    kern_return_t kr = host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO, &n, (processor_info_array_t *)&cpu, &count);
    if (kr) { printf("error: host_processor_info: %d\n", kr); return 1; }
    for (natural_t i = 0; i < n; i++)
      printf("cpu%u user %u system %u idle %u nice %u\n", i, cpu[i].cpu_ticks[CPU_STATE_USER], cpu[i].cpu_ticks[CPU_STATE_SYSTEM], cpu[i].cpu_ticks[CPU_STATE_IDLE], cpu[i].cpu_ticks[CPU_STATE_NICE]);
    return 0;
  }
  struct timex t; memset(&t, 0, sizeof t);
  int state = ntp_adjtime(&t);
  if (state < 0) { perror("error: ntp_adjtime"); return 1; }
  printf("state: %d\noffset: %ld\nfreq: %ld\nmaxerror: %ld\nesterror: %ld\nstatus: %d\nconstant: %ld\nprecision: %ld\ntolerance: %ld\n",
         state, t.offset, t.freq, t.maxerror, t.esterror, t.status, t.constant, t.precision, t.tolerance);
  return 0;
}
EOF
  limited 30 "cc -o '$tmp/native' '$tmp/native.c'" > /dev/null 2>&1 < /dev/null
fi

# The forensic families hold log lines and firewall rules, and an artifact of
# this repository is public. This reads such a document from a pipe and prints
# its shape: the size, the state and the reason of the family, the length of
# each list. Nothing else can come out: a name or a word is printed only when it
# is made of a-z, 0-9 and _, and never from inside a list. A record is what lies
# between two quotes, so that a string is never taken for structure.
cat > "$tmp/shape.awk" <<'EOF'
BEGIN { RS = "\"" }
{
  bytes += length($0) + (NR > 1)
  if (inside) {
    # A quote after an odd number of backslashes belongs to the string.
    n = 0
    for (i = length($0); i > 0 && substr($0, i, 1) == "\\"; i--) n++
    if (n % 2) { word = "?"; whole = 0; next }
    if (whole && length($0) <= 40 && $0 ~ /^[a-z0-9_]+$/) word = $0; else word = "?"
    inside = 0
    if (lists == 0 && value && (key[depth] == "state" || key[depth] == "reason")) print path(depth) ": " word
    if (kind[depth] == "[") filled[depth] = 1
    next
  }
  for (i = 1; i <= length($0); i++) {
    c = substr($0, i, 1)
    if (c == "{" || c == "[") {
      if (kind[depth] == "[") filled[depth] = 1
      depth++; kind[depth] = c; key[depth] = ""; rows[depth] = 0; filled[depth] = 0; value = 0
      if (c == "[") lists++
    } else if (c == "}" || c == "]") {
      if (c == "]") { lists--; if (lists == 0) print path(depth - 1) ".rows: " rows[depth] + filled[depth] }
      depth--; value = 0
    } else if (c == ":") { key[depth] = word; value = 1 }
    else if (c == ",") { if (kind[depth] == "[") rows[depth]++; value = 0 }
    else if (c !~ /[ \t\r\n]/) { if (kind[depth] == "[") filled[depth] = 1; if (c == "n" && value && lists == 0) print path(depth) ": null" }
  }
  inside = 1; whole = 1
}
function path(d,   j, p) { p = "document"; for (j = 1; j <= d; j++) if (kind[j] == "{") p = p "." key[j]; return p }
END { print "document.bytes: " bytes + 0 }
EOF

# --- Redaction ---------------------------------------------------------------
# Everything written goes through this: the shapes of GitHub's tokens, a JWT or
# a base64 JSON blob, and the value of an option that names a secret. collect.sh
# refuses to upload a file that still holds a token's shape.
redact() {
  sed -e 's/gh[a-z]_[A-Za-z0-9_.-]\{16,\}/[redacted]/g' \
    -e 's/github_pat_[A-Za-z0-9_]\{16,\}/[redacted]/g' \
    -e 's/eyJ[A-Za-z0-9_+/=.-]\{16,\}/[redacted]/g' \
    -e 's/\([Bb]earer\) [A-Za-z0-9_+/=.-]\{8,\}/\1 [redacted]/g' \
    -e 's/\(--*[A-Za-z-]*\([Tt]oken\|[Ss]ecret\|[Pp]assword\|jitconfig\)[= ]\)[^ "]\{8,\}/\1[redacted]/g'
}
# `\|` is not POSIX: where sed does not know it, the last rule is spelled out.
if [ "$(printf 'x --token abcdefghi' | redact)" != 'x --token [redacted]' ]; then
  redact() {
    sed -e 's/gh[a-z]_[A-Za-z0-9_.-]\{16,\}/[redacted]/g' \
      -e 's/github_pat_[A-Za-z0-9_]\{16,\}/[redacted]/g' \
      -e 's/eyJ[A-Za-z0-9_+/=.-]\{16,\}/[redacted]/g' \
      -e 's/\([Bb]earer\) [A-Za-z0-9_+/=.-]\{8,\}/\1 [redacted]/g' \
      -e 's/\([Tt]oken[= ]\)[^ "]\{8,\}/\1[redacted]/g' \
      -e 's/\([Ss]ecret[= ]\)[^ "]\{8,\}/\1[redacted]/g' \
      -e 's/\([Pp]assword[= ]\)[^ "]\{8,\}/\1[redacted]/g' \
      -e 's/\(jitconfig[= ]\)[^ "]\{8,\}/\1[redacted]/g'
  }
fi
publish() { redact < "$tmp/$1" > "$out/$1" 2>/dev/null || rm -f "$out/$1"; }

# --- Sections ----------------------------------------------------------------
# section <name> <command> [limit]: one "### name | command", its output, its
# exit code. A command killed at its limit exits 137.
section() {
  printf '### %s | %s\n' "$1" "$2"
  lim="$(allowed "${3:-$cmd_limit}")"
  if [ "$lim" -le 0 ]; then
    printf '(not run: the time allowed for the recording is spent)\n### exit 124\n'
    return 0
  fi
  limited "$lim" "$2" > "$tmp/section" 2>&1 < /dev/null
  rc=$?
  end_watchers
  if [ -s "$tmp/section" ]; then
    # By bytes, not lines: the daemon's /probe answers 300 kB on one line.
    dd if="$tmp/section" bs=1000 count=2000 2>/dev/null
    [ -z "$(tail -c 1 "$tmp/section")" ] || echo
    [ "$(wc -c < "$tmp/section")" -le 2000000 ] || echo "(cut at 2000000 bytes)"
  else
    echo '(no output)'
  fi
  printf '### exit %s\n' "$rc"
}

# A table line is `name | command`. A leading `=` marks what cannot change
# between two readings: it is in truth.before.txt only. `@PID@` is the pid of
# the process recorded in detail, `@TMP@` the folder of the helpers above.
#
# table <before|after|detail>
table() {
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    # Quoted: a ksh (OpenBSD, illumos, Solaris) reads a bare | as "or".
    name="${line%%" | "*}" cmd="${line#*" | "}"
    case "$name" in
      =*) [ "$1" = before ] || continue; name="${name#=}" ;;
    esac
    case "$cmd" in *@PID@* | *@TMP@*) cmd="$(printf '%s\n' "$cmd" | sed -e "s/@PID@/$pid/g" -e "s,@TMP@,$tmp,g")" ;; esac
    section "$name" "$cmd"
  done
}

linux() {
  cat <<'EOF'
=os.release | if [ -f /etc/os-release ]; then cat /etc/os-release; else echo "/etc/os-release is absent"; uname -a; fi
=os.kernel | cat /proc/version /proc/cmdline
=os.hostname | cat /proc/sys/kernel/hostname
=cpu.info | cat /proc/cpuinfo
=cpu.count | cat /sys/devices/system/cpu/online; nproc; if command -v getconf; then getconf _NPROCESSORS_ONLN; fi
=cpu.topology | grep -s . /sys/devices/system/cpu/cpu[0-9]*/topology/core_id /sys/devices/system/cpu/cpu[0-9]*/topology/physical_package_id /sys/devices/system/cpu/cpu[0-9]*/topology/thread_siblings_list /dev/null
cpu.frequency | grep -s . /sys/devices/system/cpu/cpu[0-9]*/cpufreq/*_freq /sys/devices/system/cpu/cpu[0-9]*/cpufreq/scaling_governor /dev/null; grep MHz /proc/cpuinfo
=cpu.cache | grep -s . /sys/devices/system/cpu/cpu0/cache/index*/size /sys/devices/system/cpu/cpu0/cache/index*/type /sys/devices/system/cpu/cpu0/cache/index*/shared_cpu_list /dev/null
=cpu.vulnerabilities | grep -s . /sys/devices/system/cpu/vulnerabilities/* /dev/null
cpu.throttle | grep -s . /sys/devices/system/cpu/cpu[0-9]*/thermal_throttle/*_count /dev/null
cpu.schedstat | cat /proc/schedstat
cpu.times | cat /proc/stat
load | cat /proc/loadavg
uptime | cat /proc/uptime
=boot.time | grep btime /proc/stat
memory.meminfo | cat /proc/meminfo
memory.vmstat | cat /proc/vmstat
memory.zones | cat /proc/zoneinfo
memory.buddy | cat /proc/buddyinfo
memory.slab | cat /proc/slabinfo
memory.features | grep -s . /sys/kernel/mm/ksm/run /sys/kernel/mm/ksm/pages_* /sys/kernel/mm/ksm/full_scans /sys/kernel/mm/transparent_hugepage/* /sys/module/zswap/parameters/* /sys/block/zram*/mm_stat /sys/block/zram*/disksize /dev/null; echo "end of KSM, THP, zswap and zram"
swap | cat /proc/swaps
interrupts | cat /proc/interrupts
softirqs | cat /proc/softirqs
pressure | grep -s . /proc/pressure/cpu /proc/pressure/memory /proc/pressure/io /proc/pressure/irq
pressure.cgroups | if [ -e /sys/fs/cgroup/cgroup.controllers ]; then find /sys/fs/cgroup -name '*.pressure' -exec grep -s . /dev/null {} +; else echo 'no cgroup v2 at /sys/fs/cgroup'; fi
filesystems.mounts | cat /proc/self/mountinfo
filesystems.proc | cat /proc/mounts
filesystems.bytes | df -a -P -k
filesystems.inodes | df -a -P -i
filesystems.statfs | cut -d' ' -f2 /proc/self/mounts | sort -u | while read -r m; do stat -f -c '%n type=%T bsize=%s frsize=%S blocks=%b bfree=%f bavail=%a files=%c ffree=%d' "$m"; done
disk.io | cat /proc/diskstats
disk.partitions | cat /proc/partitions
disk.filesystems | for f in /proc/fs/xfs/stat /sys/fs/btrfs/*/allocation/*/*_bytes /sys/fs/btrfs/*/allocation/*/bytes_used; do if [ -f "$f" ]; then echo "$f:"; cat "$f"; fi; done; echo "end of XFS and Btrfs"
=disk.nvme | for f in /sys/class/nvme/*/model /sys/class/nvme/*/firmware_rev /sys/class/nvme/*/state /sys/class/nvme/*/transport /sys/class/nvme/*/cntlid; do if [ -f "$f" ]; then echo "$f:$(cat "$f")"; fi; done; echo "end of NVMe"
=disk.devices | grep -s . /sys/block/*/size /sys/block/*/ro /sys/block/*/removable /sys/block/*/queue/rotational /sys/block/*/queue/logical_block_size /sys/block/*/queue/physical_block_size /sys/block/*/*/partition /sys/block/*/*/start /sys/block/*/*/size /sys/block/*/*/ro /sys/block/*/device/model /dev/null
=disk.raid | cat /proc/mdstat
network.counters | cat /proc/net/dev
network.addresses | if command -v ip; then ip addr show; else cat /proc/net/fib_trie /proc/net/if_inet6; fi
network.links | for f in /sys/class/net/*/mtu /sys/class/net/*/operstate /sys/class/net/*/speed /sys/class/net/*/duplex /sys/class/net/*/carrier /sys/class/net/*/carrier_changes /sys/class/net/*/flags /sys/class/net/*/address /sys/class/net/*/type /sys/class/net/*/tx_queue_len; do v="$(cat "$f" 2>/dev/null)" || v=unreadable; echo "$f:$v"; done
network.statistics | grep -s . /sys/class/net/*/statistics/* /dev/null
network.protocols | cat /proc/net/snmp /proc/net/netstat
network.protocols6 | cat /proc/net/snmp6
network.devices6 | grep -s . /proc/net/dev_snmp6/* /dev/null
network.stat | for f in /proc/net/stat/* /proc/net/xfrm_stat /proc/net/bonding/*; do if [ -f "$f" ]; then echo "$f:"; cat "$f"; fi; done; echo "end of /proc/net/stat, xfrm and bonding"
network.sockstat | cat /proc/net/sockstat /proc/net/sockstat6
network.softnet | cat /proc/net/softnet_stat
network.conntrack | grep -s . /proc/sys/net/netfilter/nf_conntrack_count /proc/sys/net/netfilter/nf_conntrack_max
network.sockets | for f in tcp tcp6 udp udp6 raw raw6; do echo "$f:"; cat "/proc/net/$f"; done
network.unix.count | awk 'END { print NR - 1 }' /proc/net/unix
network.unix | cat /proc/net/unix
network.tcp.info | if command -v ss; then ss -t -a -n -i; else echo 'ss is absent'; fi
network.qdisc | if command -v tc; then tc -s qdisc show 2>/dev/null || tc qdisc show; else echo 'tc is absent'; fi
network.ethtool | if command -v ethtool; then for i in /sys/class/net/*; do i="${i##*/}"; echo "$i:"; ethtool -i "$i" 2>&1; ethtool -S "$i" 2>&1; done; echo "end of ethtool"; else echo 'ethtool is absent'; fi
network.socket.owners | ls -l /proc/[0-9]*/fd 2>/dev/null | awk '/^\/proc\// { p = $1 } /socket:/ { print p, $NF }'
network.routes | cat /proc/net/route /proc/net/ipv6_route
network.neighbours | cat /proc/net/arp; if command -v ip; then ip neigh show; fi
=network.forwarding | grep -s . /proc/sys/net/ipv4/ip_forward /proc/sys/net/ipv4/ip_default_ttl /proc/sys/net/ipv6/conf/all/forwarding /proc/sys/net/ipv6/conf/default/hop_limit
process.stat | cat /proc/[0-9]*/stat 2>/dev/null
process.status | cat /proc/[0-9]*/status 2>/dev/null
process.io | for d in /proc/[0-9]*; do echo "$d: $(tr '\n' ' ' 2>/dev/null < "$d/io")"; done 2>/dev/null
process.descriptors | ls /proc/[0-9]*/fd 2>/dev/null | awk '/^\/proc\// { p = $1; n[p] = 0; next } NF { n[p]++ } END { for (p in n) print p, n[p] }'
process.arguments | for d in /proc/[0-9]*; do echo "$d: $(tr '\0' ' ' 2>/dev/null < "$d/cmdline")"; done 2>/dev/null
limits.kernel | grep -s . /proc/sys/fs/file-nr /proc/sys/fs/file-max /proc/sys/fs/nr_open /proc/sys/fs/inode-nr /proc/sys/kernel/pid_max /proc/sys/kernel/threads-max /proc/sys/kernel/random/entropy_avail /proc/sys/kernel/random/poolsize /proc/sys/vm/overcommit_memory /proc/sys/vm/swappiness
limits.shell | cat /proc/self/limits; ulimit -a
limits.hard | ulimit -H -a
limits.sysctls | grep -s . /proc/sys/net/core/somaxconn /proc/sys/vm/max_map_count /proc/sys/kernel/hung_task_* /proc/sys/kernel/tainted /proc/sys/kernel/osrelease /proc/sys/kernel/task_delayacct /proc/sys/kernel/perf_event_paranoid /proc/sys/net/ipv6/conf/all/hop_limit /proc/sys/net/netfilter/nf_conntrack_buckets
limits.cgroup.controllers | cat /proc/cgroups
limits.cgroup | cat /proc/self/cgroup; grep -s . /sys/fs/cgroup/cpu.max /sys/fs/cgroup/cpu.stat /sys/fs/cgroup/cpu.weight /sys/fs/cgroup/memory.* /sys/fs/cgroup/pids.* /sys/fs/cgroup/io.* /sys/fs/cgroup/cpuset.*
sensors | grep -s . /sys/class/thermal/*/type /sys/class/thermal/*/temp /sys/class/thermal/*/cur_state /sys/class/thermal/*/max_state /sys/class/hwmon/hwmon*/name /sys/class/hwmon/hwmon*/*_input /dev/null
power | grep -s . /sys/class/power_supply/*/type /sys/class/power_supply/*/online /sys/class/power_supply/*/status /sys/class/power_supply/*/capacity /dev/null
users | who; echo "logged in: $(who | wc -l)"
clock.time | date -u '+%Y-%m-%dT%H:%M:%SZ %s'; date '+%Z %z'
clock.source | grep -s . /sys/devices/system/clocksource/clocksource0/current_clocksource /sys/devices/system/clocksource/clocksource0/available_clocksource
clock.sync | if command -v timedatectl; then timedatectl show; timedatectl show-timesync 2>/dev/null; fi; if command -v chronyc; then chronyc -n tracking; fi; if command -v adjtimex; then adjtimex; fi
clock.adjtime | if command -v perl; then perl @TMP@/adjtime.pl; elif command -v python3; then python3 -I @TMP@/adjtime.py; elif command -v adjtimex; then adjtimex; else echo 'no perl, python3 or adjtimex'; fi
virtualisation | if command -v systemd-detect-virt; then systemd-detect-virt; fi; grep -s . /sys/class/dmi/id/sys_vendor /sys/class/dmi/id/product_name /sys/class/dmi/id/bios_vendor /sys/hypervisor/type; grep -c '^flags.* hypervisor' /proc/cpuinfo; for f in /.dockerenv /run/.containerenv; do if [ -e "$f" ]; then echo "$f exists"; else echo "$f is absent"; fi; done
ipc | cat /proc/sysvipc/shm /proc/sysvipc/sem /proc/sysvipc/msg; grep -s . /proc/sys/kernel/shmmax /proc/sys/kernel/shmall /proc/sys/kernel/shmmni /proc/sys/kernel/sem /proc/sys/kernel/msgmni
=pci | grep -s . /sys/bus/pci/devices/*/vendor /sys/bus/pci/devices/*/device /sys/bus/pci/devices/*/class /sys/bus/pci/devices/*/*_link_speed /sys/bus/pci/devices/*/*_link_width /dev/null
services | if command -v systemctl; then systemctl list-units --type=service --all --no-pager --plain --no-legend; elif command -v rc-status; then rc-status -a; else for f in /etc/init.d /etc/sv /etc/dinit.d; do if [ -d "$f" ]; then ls -d "$f"/*; else echo "$f is absent"; fi; done; fi
services.details | if command -v systemctl; then systemctl show --type=service --all --no-pager -p Id,Type,LoadState,ActiveState,SubState,UnitFileState,Result,MainPID,NRestarts,ExecMainStatus,ExecMainCode,ActiveEnterTimestamp,ActiveEnterTimestampMonotonic,InactiveEnterTimestampMonotonic,MemoryCurrent,MemoryPeak,MemoryMax,CPUUsageNSec,TasksCurrent,TasksMax,IOReadBytes,IOWriteBytes,IPIngressBytes,IPEgressBytes,ControlGroup,WatchdogUSec; else echo 'systemctl is absent'; fi
=os.reboot | for f in /run/reboot-required /run/reboot-required.pkgs /var/run/reboot-required; do if [ -e "$f" ]; then echo "$f:"; cat "$f"; fi; done; if [ -d /lib/modules ]; then ls /lib/modules; else echo '/lib/modules is absent'; fi; uname -r
=os.libc | if command -v ldd; then ldd --version 2>&1 | head -2; else echo 'ldd is absent'; fi; if command -v systemctl; then systemctl --version | head -1; systemctl is-system-running; fi; echo "end of the C library and systemd"
=cpu.isolated | for f in /sys/devices/system/cpu/isolated /sys/devices/system/cpu/nohz_full; do if [ -e "$f" ]; then echo "$f:$(cat "$f")"; fi; done; echo "end of isolated processors"
services.supervisors | for d in /proc/[0-9]*; do case "$(cat "$d/comm" 2>/dev/null)" in runsvdir | s6-svscan | dinit) echo "$d: $(tr '\0' ' ' 2>/dev/null < "$d/cmdline")" ;; esac; done; echo "end of runsvdir, s6-svscan and dinit"
services.dinit | if command -v dinitctl; then dinitctl list; else echo 'dinitctl is absent'; fi
services.s6 | if command -v s6-svstat; then for s in /run/service/* /run/service/*/log /etc/service/* /var/service/*; do if [ -d "$s" ]; then echo "$s: $(s6-svstat "$s" 2>&1)"; fi; done; else echo 's6-svstat is absent'; fi
services.runit | if command -v sv; then for s in /etc/service/* /var/service/* /run/service/*; do if [ -d "$s" ]; then sv status "$s"; fi; done; else echo 'sv is absent'; fi
EOF
}
linux_detail() {
  cat <<'EOF'
process.detail.stat | cat /proc/@PID@/stat /proc/@PID@/statm
process.detail.status | cat /proc/@PID@/status
process.detail.io | cat /proc/@PID@/io
process.detail.limits | cat /proc/@PID@/limits
process.detail.sched | cat /proc/@PID@/schedstat /proc/@PID@/oom_score /proc/@PID@/cgroup
process.detail.memory | cat /proc/@PID@/smaps_rollup
process.detail.descriptors | ls -l /proc/@PID@/fd
EOF
}

freebsd() {
  cat <<'EOF'
=os.release | uname -a; freebsd-version -ku; cat /etc/os-release; sysctl kern.osreldate kern.hostname
=cpu.info | sysctl hw.model hw.machine hw.machine_arch hw.ncpu; sysctl -i hw.clockrate machdep.tsc_freq
=cpu.topology | sysctl -i kern.smp.cpus kern.smp.cores kern.smp.threads_per_core kern.sched.topology_spec
cpu.frequency | sysctl -i dev.cpu
cpu.times | sysctl kern.cp_time kern.cp_times kern.clockrate
load | sysctl vm.loadavg
uptime | uptime
=boot.time | sysctl kern.boottime
memory.physical | sysctl hw.physmem hw.realmem hw.usermem hw.pagesize
memory.counters | sysctl vm.stats vm.vmtotal vm.kmem_size vfs.bufspace vfs.numvnodes kern.maxvnodes
memory.vmstat | vmstat -s
swap | swapinfo -k; sysctl vm.swap_total vm.swap_reserved vm.nswapdev
interrupts | vmstat -i -a
filesystems.mounts | mount -v
filesystems.bytes | df -a -k -T -i
disk.io | iostat -I -x
=disk.devices | sysctl kern.disks; geom disk list
network.interfaces | ifconfig -a
network.counters | netstat -i -b -d -n -W
network.protocols | netstat -s
network.memory | netstat -m
network.sockets | netstat -a -n -W
network.socket.owners | sockstat -4 -6
network.unix | netstat -a -n -W -f unix
network.unix.owners | sockstat -u
network.socket.count | sysctl kern.ipc.numopensockets kern.ipc.maxsockets
network.softirq | netstat -Q
network.routes | netstat -r -n -W
network.neighbours | arp -a -n; ndp -a -n
=network.forwarding | sysctl net.inet.ip.forwarding net.inet6.ip6.forwarding net.inet.ip.ttl net.inet6.ip6.hlim
process.list | ps -axww -o pid,ppid,pgid,uid,user,state,nlwp,pri,nice,time,usertime,systime,etimes,vsz,rss,majflt,minflt,nvcsw,nivcsw,inblk,oublk,command
process.threads | ps -axHww -o pid,lwp,state,time,comm
process.rusage | procstat -a -r
process.descriptors | procstat -a -f | awk 'NR > 1 { n[$1]++ } END { for (p in n) print p, n[p] }'
limits.kernel | sysctl kern.maxproc kern.maxprocperuid kern.pid_max kern.maxfiles kern.maxfilesperproc kern.openfiles kern.threads.max_threads_per_proc
limits.shell | ulimit -a
limits.hard | ulimit -H -a
limits.sysctls | sysctl -i kern.ipc.shmall kern.ipc.soacceptqueue kern.ipc.somaxconn kern.bootfile kern.hz kern.stathz kern.argmax kern.racct.enable security.jail.jid vfs.root.mountfrom machdep.bootmethod vm.bufmem net.inet.tcp.pcbcount net.inet.tcp.tw_pcbcount net.isr
limits.quota | repquota -a; rctl
sensors | sysctl -a | grep -E 'temperature|thermal|fan'
power | acpiconf -i 0; sysctl -i hw.acpi.acline hw.acpi.battery
users | who -a; w -n
clock.time | date -u '+%Y-%m-%dT%H:%M:%SZ %s'; date '+%Z %z'
clock.sync | ntptime; sysctl kern.timecounter
=virtualisation | sysctl kern.vm_guest security.jail.jailed; kenv -q | grep '^smbios.system'
=boot.loader | kenv -q | grep -E '^(boot_.*|bootfile|kernel|kernelname|kernel_options|loaddev|currdev|console|vfs.root.mountfrom)='
ipc | ipcs -a; sysctl kern.ipc.shmmax kern.ipc.shmmni kern.ipc.semmni kern.ipc.semmns kern.ipc.msgmni kern.ipc.msgtql
=pci | pciconf -l
pci.links | pciconf -l -c
zfs.arc | sysctl -i kstat.zfs.misc.arcstats
zfs.kstats | sysctl -i kstat.zfs.misc | grep -v -E 'misc\.(arcstats|dbgmsg)'
=services | service -e
EOF
}
freebsd_detail() {
  cat <<'EOF'
process.detail.ps | ps -ww -o pid,ppid,uid,state,nlwp,pri,nice,time,usertime,systime,etimes,vsz,rss,tsiz,dsiz,ssiz,majflt,minflt,nvcsw,nivcsw,inblk,oublk,command -p @PID@
process.detail.rusage | procstat -r @PID@
process.detail.threads | procstat -t @PID@
process.detail.descriptors | procstat -f @PID@
process.detail.limits | procstat -l @PID@
process.detail.credentials | procstat -s @PID@
EOF
}

openbsd() {
  cat <<'EOF'
=os.release | uname -a; sysctl kern.version kern.osrelease kern.hostname
=cpu.info | sysctl hw.model hw.machine hw.ncpu hw.ncpufound hw.ncpuonline hw.byteorder
cpu.frequency | sysctl hw.cpuspeed
cpu.times | sysctl kern.cp_time kern.clockrate
cpu.percore | top -b -d 2 -s 1 0
load | sysctl vm.loadavg
uptime | uptime
=boot.time | sysctl kern.boottime
=memory.physical | sysctl hw.physmem hw.usermem hw.pagesize
memory.counters | vmstat -s
memory.summary | vmstat; top -b -n 1
memory.uvm | systat -b uvm
swap | swapctl -l -k
interrupts | vmstat -i
filesystems.mounts | mount -v
filesystems.bytes | df -k -i
disk.io | iostat -I -D
disk.io.detail | systat -b iostat
=disk.devices | sysctl hw.disknames hw.diskcount
disk.raid | bioctl softraid0; echo 'end of softraid volumes'
network.interfaces | ifconfig -A
network.counters.bytes | netstat -i -b -n
network.counters.packets | netstat -i -n
network.counters.drops | netstat -i -d -n
network.protocols | netstat -s
network.memory | netstat -m
network.sockets | netstat -a -n
network.socket.owners | fstat | grep -E 'internet6?|USER'
network.unix.owners | fstat | grep -E ' unix |USER'
network.routes | netstat -r -n
network.neighbours | arp -a -n; ndp -a -n
network.filter | pfctl -s info; pfctl -s memory
=network.forwarding | sysctl net.inet.ip.forwarding net.inet6.ip6.forwarding net.inet.ip.ttl net.inet6.ip6.hlim
process.list | ps -axww -o pid,ppid,pgid,uid,user,state,pri,nice,cputime,etime,vsz,rss,tsiz,dsiz,ssiz,majflt,minflt,nvcsw,nivcsw,inblk,oublk,command
process.threads | ps -axHww -o pid,tid,state,cputime,comm
process.descriptors | fstat | awk 'NR > 1 && $4 ~ /^[0-9]/ { n[$3]++ } END { for (p in n) print p, n[p] }'
limits.kernel | sysctl kern.maxproc kern.nprocs kern.maxthread kern.nthreads kern.maxfiles kern.nfiles kern.maxvnodes kern.numvnodes kern.somaxconn
limits.shell | ulimit -a
limits.hard | ulimit -H -a
limits.sysctls | sysctl kern.securelevel kern.argmax kern.tty net.inet.tcp net.inet.ip
limits.quota | repquota -a
sensors | sysctl hw.sensors
power | apm -v; sysctl hw.power
users | who; echo "logged in: $(who | wc -l)"; w
clock.time | date -u '+%Y-%m-%dT%H:%M:%SZ %s'; date '+%Z %z'
clock.sync | ntpctl -s all; sysctl kern.timecounter
=virtualisation | sysctl hw.vendor hw.product; dmesg | grep -E -i 'pvbus|virtio|qemu' | head -20
ipc | ipcs -a; sysctl kern.shminfo kern.seminfo
=pci | pcidump
=services | for f in /etc/rc.conf /etc/rc.conf.local; do if [ -f "$f" ]; then echo "$f:"; grep '^[a-z]' "$f"; else echo "$f is absent"; fi; done
EOF
}
openbsd_detail() {
  cat <<'EOF'
process.detail.ps | ps -ww -o pid,ppid,uid,state,pri,nice,cputime,etime,vsz,rss,tsiz,dsiz,ssiz,majflt,minflt,nvcsw,nivcsw,inblk,oublk,maxrss,command -p @PID@
process.detail.threads | ps -H -ww -o pid,tid,state,cputime,comm -p @PID@
process.detail.descriptors | fstat -p @PID@
EOF
}

netbsd() {
  cat <<'EOF'
=os.release | uname -a; sysctl kern.version kern.osrelease kern.hostname
=cpu.info | sysctl hw.model hw.machine hw.machine_arch hw.ncpu hw.ncpuonline; sysctl machdep.cpu_brand; cpuctl list
=cpu.identify | cpuctl identify 0
cpu.frequency | sysctl machdep | grep -i freq
cpu.times | sysctl kern.cp_time kern.clockrate
cpu.percore | top -b -1 -d 2 -s 1 0
cpu.ticks | cat /proc/stat
load | sysctl vm.loadavg
uptime | uptime
=boot.time | sysctl kern.boottime
=memory.physical | sysctl hw.physmem64 hw.usermem64 hw.pagesize
memory.counters | vmstat -s
memory.kernel | sysctl vm vfs.generic
memory.proc | cat /proc/meminfo
swap | swapctl -l -k; swapctl -s -k
interrupts | vmstat -i
interrupts.events | vmstat -e
filesystems.mounts | mount -v
filesystems.bytes | df -a -k
filesystems.statvfs | df -a -G
disk.io | iostat -I -x
disk.io.detail | iostat -I -D
=disk.devices | sysctl hw.disknames; drvctl -l
=hw.tree | drvctl -l -t
=os.distro | cat /etc/release
=cpu.sets | psrset; cpuctl list
network.interfaces | ifconfig -a -v
network.counters.bytes | netstat -i -b -n
network.counters.packets | netstat -i -d -n
network.protocols | netstat -s
network.memory | netstat -m
network.sockets | netstat -a -n
network.socket.owners | sockstat -n
network.routes | netstat -r -n
network.neighbours | arp -a -n; ndp -a -n
=network.forwarding | sysctl net.inet.ip.forwarding net.inet6.ip6.forwarding net.inet.ip.ttl net.inet6.ip6.hlim
process.list | ps -axww -o pid,ppid,pgid,uid,user,state,nlwp,pri,nice,time,etime,vsz,rss,tsiz,majflt,minflt,nvcsw,nivcsw,inblk,oublk,command
process.threads | ps -axsww -o pid,lid,lstate,ltime,comm
process.descriptors | fstat | awk 'NR > 1 && $4 ~ /^[0-9]/ { n[$3]++ } END { for (p in n) print p, n[p] }'
limits.kernel | sysctl kern.maxproc kern.maxfiles kern.maxvnodes kern.maxlwp kern.somaxkva
limits.shell | ulimit -a
limits.hard | ulimit -H -a
limits.quota | repquota -a
sensors | envstat -r
power | envstat -d acpibat0; envstat -d acpiacad0
users | who -a; w -n
clock.time | date -u '+%Y-%m-%dT%H:%M:%SZ %s'; date '+%Z %z'
clock.sync | ntptime; sysctl kern.timecounter
=virtualisation | sysctl machdep | grep -E 'dmi|hypervisor|cpu_brand'; dmesg | grep -E -i 'virtio|qemu|hypervisor' | head -20
ipc | ipcs -a; sysctl kern.ipc
=pci | pcictl pci0 list
=services | sysctl init.root; ls /var/run
EOF
}
netbsd_detail() {
  cat <<'EOF'
process.detail.ps | ps -ww -o pid,ppid,uid,state,nlwp,pri,nice,time,etime,vsz,rss,tsiz,majflt,minflt,nvcsw,nivcsw,inblk,oublk,command -p @PID@
process.detail.threads | ps -s -ww -o pid,lid,lstate,ltime,comm -p @PID@
process.detail.descriptors | fstat -p @PID@
process.detail.limits | sysctl proc.@PID@
EOF
}

darwin() {
  cat <<'EOF'
=os.release | uname -a; sw_vers; sysctl kern.osversion kern.hostname
=cpu.info | sysctl machdep.cpu hw.ncpu hw.physicalcpu hw.logicalcpu hw.activecpu hw.packages hw.cputype hw.cpusubtype; sysctl hw.perflevel0 hw.nperflevels
=cpu.frequency | sysctl hw.cpufrequency hw.cpufrequency_max hw.tbfrequency kern.clockrate; ioreg -r -d 1 -n cpu0 -w 0 | grep -i freq
cpu.usage | top -l 2 -n 0 -s 1
cpu.ticks | @TMP@/native ticks
cpu.percore | sudo -n powermetrics -n 1 -i 1000 -s cpu_power
interrupts | sudo -n powermetrics -n 1 -i 1000 -s interrupts
load | sysctl vm.loadavg
uptime | uptime
=boot.time | sysctl kern.boottime
memory.counters | vm_stat
memory.kernel | sysctl hw.memsize hw.memsize_usable hw.pagesize vm.pages vm.page_pageable_internal_count vm.page_pageable_external_count vm.page_purgeable_count vm.compressor_mode vm.compressor_bytes_used vm.compressor_compressed_bytes vm.memory_pressure kern.memorystatus_vm_pressure_level
memory.pressure | memory_pressure -Q
swap | sysctl vm.swapusage; ls -l /private/var/vm
filesystems.mounts | mount
filesystems.bytes | df -k
=filesystems.apfs | diskutil apfs list
disk.io | ioreg -r -c IOBlockStorageDriver -l -d 2 -w 0 | grep -E '"Statistics"|"BSD Name"|IOBlockStorageDriver'
disk.io.totals | iostat -I -d
=disk.devices | diskutil list
network.interfaces | ifconfig -a -v
network.counters | netstat -i -b -d -n
network.protocols | netstat -s
network.memory | netstat -m
network.sockets | netstat -a -n -v
network.socket.owners | sudo -n lsof -nP -i
network.routes | netstat -r -n
network.routes.all | netstat -r -n -a
network.filter | sudo -n pfctl -s info
network.neighbours | arp -a -n; ndp -a -n
=network.ports | networksetup -listallhardwareports
=network.forwarding | sysctl net.inet.ip.forwarding net.inet6.ip6.forwarding net.inet.ip.ttl net.inet6.ip6.hlim
process.list | ps -axww -o pid,ppid,pgid,uid,user,state,pri,nice,time,utime,etime,vsz,rss,wq,command
process.counters | top -l 1 -stats pid,ppid,state,time,threads,ports,mem,vsize,faults,pageins,cow,csw,sysbsd,sysmach,command
process.threads | sudo -n ps -axM | wc -l
process.descriptors | sudo -n lsof -nP -b -w -d 0-9999 -F p | awk '/^p/ { p = substr($0, 2) } /^f/ { n[p]++ } END { for (p in n) print p, n[p] }'
limits.kernel | sysctl kern.maxproc kern.maxprocperuid kern.maxfiles kern.maxfilesperproc kern.num_files kern.num_vnodes kern.maxvnodes kern.num_tasks kern.num_threads kern.num_taskthreads
limits.shell | ulimit -a; launchctl limit
limits.hard | ulimit -H -a
sensors | pmset -g therm
power | pmset -g batt; pmset -g ac; ioreg -r -c AppleSmartBattery -w 0
users | who -a; w
clock.time | date -u '+%Y-%m-%dT%H:%M:%SZ %s'; date '+%Z %z'
clock.sync | sudo -n systemsetup -getusingnetworktime; sudo -n systemsetup -getnetworktimeserver
clock.adjtime | @TMP@/native adjtime
=virtualisation | sysctl kern.hv_vmm_present hw.model hw.target hw.product
ipc | ipcs -a; sysctl kern.sysv
=pci | ioreg -r -c IOPCIDevice -d 1 -w 0 | grep -E 'class IOPCIDevice|"vendor-id"|"device-id"|"class-code"'
gpu | ioreg -r -c IOAccelerator -d 1 -w 0 | grep -E 'class |"PerformanceStatistics"|"model"'
=services | sudo -n launchctl list
EOF
}
darwin_detail() {
  cat <<'EOF'
process.detail.ps | ps -ww -o pid,ppid,uid,state,pri,nice,time,utime,etime,vsz,rss,wq,command -p @PID@
process.detail.counters | top -l 1 -pid @PID@ -stats pid,ppid,state,time,threads,ports,mem,vsize,faults,pageins,cow,csw,sysbsd,sysmach,command | tail -2
process.detail.threads | sudo -n ps -M -p @PID@
process.detail.descriptors | sudo -n lsof -nP -b -w -p @PID@
EOF
}

# illumos and Solaris: kstat -p prints the kernel's counters raw, one a line.
sunos() {
  cat <<'EOF'
=os.release | uname -a; cat /etc/release; hostname
=cpu.info | psrinfo -v; psrinfo -p -v
=cpu.info.kstat | kstat -p -m cpu_info
cpu.times | kstat -p -m cpu -n sys
cpu.times.legacy | kstat -p -m cpu_stat
cpu.vm | kstat -p -m cpu -n vm
load | kstat -p unix:0:system_misc
uptime | uptime
memory.pages | kstat -p unix:0:system_pages
memory.physical | prtconf | head -3; pagesize
memory.vminfo | kstat -p unix:0:vminfo; kstat -p unix:0:sysinfo
memory.counters | vmstat -s
swap | swap -l; swap -s
interrupts | vmstat -i
filesystems.mounts | cat /etc/mnttab
filesystems.bytes | df -k
filesystems.statvfs | df -g
filesystems.zfs | zfs list -H -p -o name,used,available,referenced,mountpoint; zpool list
disk.io | kstat -p -c disk
disk.errors | iostat -E -n
disk.summary | iostat -x -n
disk.svm | if command -v metastat; then metastat 2>&1 || metadb; else echo 'metastat is absent'; fi
network.interfaces | ifconfig -a
network.links | dladm show-link; dladm show-phys; dladm show-ether
network.counters | kstat -p -c net
network.summary | netstat -i -n
network.protocols | netstat -s
network.protocols.kstat | kstat -p -c mib2
network.sockets | netstat -a -n
network.socket.owners | netstat -a -n -u
network.unix | netstat -a -n -u -f unix
network.routes | netstat -r -n
network.neighbours | netstat -p -n
=network.forwarding | ipadm show-prop -p forwarding ipv4; ipadm show-prop -p forwarding ipv6; ipadm show-prop -p ttl ipv4; ipadm show-prop -p hoplimit ipv6
process.list | ps -e -o pid,ppid,pgid,uid,user,s,nlwp,pri,nice,time,etime,vsz,rss,args
process.usage | prstat -c -n 1000 1 1
process.microstates | prstat -c -m -n 1000 1 1
process.descriptors | ls /proc/[0-9]*/fd 2>/dev/null | awk '/^\/proc\// { p = $1; n[p] = 0; next } NF { n[p]++ } END { for (p in n) print p, n[p] }'
limits.kernel | kstat -p unix:0:var; kstat -p unix:0:file_cache; kstat -p unix:0:process_cache
limits.shell | ulimit -a
limits.hard | ulimit -H -a
limits.resource | prctl -P -t privileged $$
=limits.system | sysdef -i | tail -60
sensors | /usr/lib/fm/fmd/fmtopo -V '*sensor=*'; prtpicl -c temperature-sensor
power | kstat -p -m acpi_drv
users | who -a; w
clock.time | date -u '+%Y-%m-%dT%H:%M:%SZ %s'; date '+%Z %z'
clock.sync | if command -v ntpq; then ntpq -p -n; fi; if command -v chronyc; then chronyc -n tracking; fi; svcs -H -a | grep -E 'ntp|chrony|ptp' || echo 'no time service in svcs -a'
clock.adjtime | perl @TMP@/adjtime.pl
=virtualisation | zonename; if command -v virtinfo; then virtinfo; fi; smbios -t 1; isainfo -x
ipc | ipcs -a
=pci | prtconf -d | grep -E 'pci[0-9a-f]*,'
zfs.arc | kstat -p zfs:0:arcstats
zfs.kstats | kstat -p zfs:0:abdstats zfs:0:zfetchstats zfs:0:vdev_cache_stats zfs:0:vdev_mirror_stats zfs:0:dbufstats zfs:0:dmu_tx zfs:0:zil
services | svcs -H -a
EOF
}
sunos_detail() {
  cat <<'EOF'
process.detail.ps | ps -o pid,ppid,uid,s,nlwp,pri,nice,time,etime,vsz,rss,args -p @PID@
process.detail.usage | prstat -c -p @PID@ 1 1; prstat -c -m -L -p @PID@ 1 1
process.detail.time | ptime -p @PID@
process.detail.limits | plimit @PID@
process.detail.descriptors | pfiles -n @PID@ || pfiles @PID@
process.detail.memory | pmap -x @PID@ | tail -1
process.detail.credentials | pcred @PID@
EOF
}

case "$os" in
  Linux)   sys=linux   sample='cat /proc/@PID@/stat /proc/@PID@/status /proc/@PID@/io; ls /proc/@PID@/fd | wc -l; ls -l /proc/@PID@/fd' ;;
  FreeBSD) sys=freebsd sample='ps -ww -o pid,ppid,uid,state,nlwp,time,usertime,systime,vsz,rss,tsiz,dsiz,ssiz,majflt,minflt,nvcsw,nivcsw,command -p @PID@; procstat -r @PID@; procstat -f @PID@' ;;
  OpenBSD) sys=openbsd sample='ps -ww -o pid,ppid,uid,state,cputime,vsz,rss,tsiz,dsiz,ssiz,majflt,minflt,nvcsw,nivcsw,command -p @PID@; fstat -p @PID@; ps -H -ww -o tid,state -p @PID@' ;;
  NetBSD)  sys=netbsd  sample='ps -ww -o pid,ppid,uid,state,nlwp,time,vsz,rss,tsiz,majflt,minflt,nvcsw,nivcsw,command -p @PID@; fstat -p @PID@' ;;
  Darwin)  sys=darwin  sample='ps -ww -o pid,ppid,uid,state,time,utime,vsz,rss,command -p @PID@; lsof -nP -b -w -p @PID@' ;;
  *)       sys=sunos   sample='ps -o pid,ppid,uid,s,nlwp,time,vsz,rss,args -p @PID@; ls /proc/@PID@/fd | wc -l; netstat -a -n -u | awk "/ @PID@ /"' ;;
esac

# "pid ppid cputime arguments" of every process. Not `ps -e` everywhere: on a
# BSD that option prints each process's environment.
all_processes() {
  if [ "$sys" = sunos ]; then ps -e -o pid= -o ppid= -o time= -o args=; else ps -axww -o pid= -o ppid= -o time= -o command=; fi 2>/dev/null
}

# The process recorded in detail on both sides of the probe: of init's children,
# the one with the most CPU time so far, which has something to compare. Only
# init's children, and no shell: what else is busy seconds after a boot (OpenBSD
# relinking its kernel) is gone before the second reading. Else init itself.
busiest() {
  if [ "$sys" = linux ]; then
    # ppid, utime and stime, after the command name (which may hold spaces).
    cat /proc/[0-9]*/stat 2>/dev/null | awk '/\((sh|bash|dash|ash)\)/ { next } { p = $1; sub(/^.*\) /, ""); if ($2 == 1 && $12 + $13 > m) { m = $12 + $13; b = p } } END { print b + 0 }'
  else
    all_processes | awk '$2 == 1 && $4 !~ /(^|\/)-?k?sh$/ { n = split($3, t, /[-:]/); s = 0; for (i = 1; i <= n; i++) s = s * 60 + t[i]; if (s > m) { m = s; b = $1 } } END { print b + 0 }'
  fi
}
pid="$(busiest)"
[ "${pid:-0}" -gt 0 ] || pid=1

truth() {
  {
    echo "# $os, $1 the probe, from $(date -u '+%Y-%m-%dT%H:%M:%SZ'); detailed process: $pid"
    "$sys" | table "$1"
    "${sys}_detail" | table detail
    echo "# done at $(date -u '+%Y-%m-%dT%H:%M:%SZ')"
  } > "$tmp/truth.$1.txt"
  publish "truth.$1.txt"
}

note() { printf '%s: %s\n' "$1" "$2" >> "$tmp/meta.txt"; publish meta.txt; }

# start <name> <command...>: in the background, as a child of a waiting shell,
# so that its pid is the command's own and its exit code is kept.
start() {
  _n="$1"; shift
  rm -f "$tmp/$_n.pid" "$tmp/$_n.rc"
  (
    # shellcheck disable=SC2016 # expanded by the inner shell
    PATH="$agent_path" "$shell" -c 'echo $$ > "$0"; exec "$@"' "$tmp/$_n.pid" "$@" > "$tmp/$_n.stdout" 2> "$tmp/$_n.stderr" < /dev/null
    echo $? > "$tmp/$_n.rc.new"; mv "$tmp/$_n.rc.new" "$tmp/$_n.rc"
  ) &
}
shell="$(command -v sh)"

# probe <n>: the agent's document, its stderr apart, and what the system said of
# the probing process itself, the only one a one-shot probe details.
probe() {
  agent="$(allowed "$agent_limit")" since="$(now)"
  note "probe.$1.start" "$since"
  start "probe.$1" "$bin" --probe
  waited=0
  : > "$tmp/probe.$1.process.txt"
  # The first sample must not depend on who wins the race for the pid file: a
  # probe may be gone a second later. Shell builtins only, then the time for the
  # shell to become the binary (whole seconds where sleep takes no fraction).
  spins=0
  while [ ! -s "$tmp/probe.$1.pid" ] && [ "$spins" -lt 200000 ]; do spins=$((spins + 1)); done
  sleep 0.2 2>/dev/null || sleep 1
  while [ ! -f "$tmp/probe.$1.rc" ]; do
    p="$(cat "$tmp/probe.$1.pid" 2>/dev/null)"
    if [ -n "$p" ]; then
      if [ "$waited" -ge "$agent" ]; then kill -9 "$p" 2>/dev/null; note "probe.$1.killed" "after ${agent}s"; fi
      [ "$waited" -ge 5 ] || section "probe.process.${waited}s" "$(printf '%s\n' "$sample" | sed "s/@PID@/$p/g")" >> "$tmp/probe.$1.process.txt"
    fi
    sleep 1
    waited=$((waited + 1))
    [ "$waited" -le $((agent + 5)) ] || break
  done
  note "probe.$1.end" "$(now)"
  took=$(($(now) - since))
  note "probe.$1.exit" "$(cat "$tmp/probe.$1.rc" 2>/dev/null || echo unknown)"
  mv "$tmp/probe.$1.stdout" "$tmp/probe.$1.json"
  mv "$tmp/probe.$1.stderr" "$tmp/probe.$1.err"
  [ -s "$tmp/probe.$1.json" ] && publish "probe.$1.json"
  publish "probe.$1.err"
  publish "probe.$1.process.txt"
}

# as_nobody <how> <seconds> <script>: runs a script file as an unprivileged user.
as_nobody() {
  case "$1" in
    setpriv) limited "$2" "setpriv --reuid=65534 --regid=65534 --clear-groups sh $3" ;;
    su-s) limited "$2" "su -s /bin/sh nobody -c 'sh $3'" ;;
    su-m) limited "$2" "su -m nobody -c 'sh $3'" ;;
    su) limited "$2" "su nobody -c 'sh $3'" ;;
  esac
}

# The same probe as nobody, through whatever the base system has to become it.
probe_user() {
  [ "$(id -u)" = 0 ] || { note probe.user "not run: the leg is not root, probe.1 is already unprivileged"; return; }
  room probe.user || return
  echo 'id -u' > "$tmp/whoami.sh"
  # A copy: the packages install the binary for root and its group only.
  cp "$bin" "$tmp/supervizio" && chmod 755 "$tmp/supervizio"
  printf 'cd / && exec "%s" --probe\n' "$tmp/supervizio" > "$tmp/probe.sh"
  chmod 755 "$tmp"; chmod 644 "$tmp/whoami.sh" "$tmp/probe.sh"
  for how in setpriv su-s su-m su; do
    who="$(cd / && as_nobody "$how" 10 "$tmp/whoami.sh" 2>/dev/null < /dev/null | tail -1)"
    case "$who" in '' | 0 | *[!0-9]*) continue ;; esac
    note probe.user.method "$how"
    note probe.user.uid "$who"
    (cd / && as_nobody "$how" "$(allowed "$agent_limit")" "$tmp/probe.sh") > "$tmp/probe.user.json" 2> "$tmp/probe.user.err" < /dev/null
    note probe.user.exit "$?"
    [ -s "$tmp/probe.user.json" ] && publish probe.user.json
    publish probe.user.err
    return
  done
  note probe.user "not run: no base command here becomes another user"
}

# The probe as root on macOS, whose legs are not root but may become it. Nowhere
# else: a recorder run by hand must not use its caller's sudo. The limit runs as
# root too: nobody else may kill what sudo starts.
probe_root() {
  if [ "$os" != Darwin ] || [ "$(id -u)" = 0 ]; then return; fi
  sudo -n true 2>/dev/null < /dev/null || { note probe.root "not run: no sudo without a password"; return; }
  room probe.root || return
  # shellcheck disable=SC2024 # the files are ours, only the probe is root's
  sudo -n perl "$tmp/limit.pl" "$(allowed "$agent_limit")" "$bin" --probe > "$tmp/probe.root.json" 2> "$tmp/probe.root.err" < /dev/null
  note probe.root.exit "$?"
  [ -s "$tmp/probe.root.json" ] && publish probe.root.json
  publish probe.root.err
}

# The document a person reads. Its exit code is in meta.txt.
probe_text() {
  room probe.text || return
  limited "$(allowed "$agent_limit")" "PATH='$agent_path' '$bin' --probe -format text" > "$tmp/probe.txt" 2> "$tmp/probe.txt.err" < /dev/null
  note probe.text.exit "$?"
  [ -s "$tmp/probe.txt" ] && publish probe.txt
}

# The families that hold log lines and rules: their shape, from a pipe. The
# document is never in a file, and what the agent says beside it is not kept.
forensic() {
  room forensic || return
  : > "$tmp/forensic.txt"
  for family in logs firewall; do
    rm -f "$tmp/forensic.rc"
    limited "$(allowed 30)" "{ '$bin' --inventory $family --forensic 2> /dev/null; echo \$? > '$tmp/forensic.rc'; } | awk -f '$tmp/shape.awk'" < /dev/null 2> /dev/null \
      | sed "s/^/$family./" >> "$tmp/forensic.txt"
    note "forensic.$family.exit" "$(cat "$tmp/forensic.rc" 2>/dev/null || echo "none: killed at its limit")"
  done
  [ -s "$tmp/forensic.txt" ] && publish forensic.txt
}

inventory() {
  room inventory || return
  limited "$(allowed "$agent_limit")" "'$bin' --inventory all" > "$tmp/inventory.json" 2> "$tmp/inventory.err" < /dev/null
  note inventory.exit "$?"
  [ -s "$tmp/inventory.json" ] && publish inventory.json
  publish inventory.err
}

# http <path>: the exact command that prints status line, headers and body of
# GET <path>, with what the base system has. HTTP/1.0, so the body comes whole.
http() {
  # A slow system's /probe takes as long as its --probe does.
  url="$1" wait=15
  [ "$wait" -ge $((took + 10)) ] || wait=$((took + 10))
  req="printf 'GET $1 HTTP/1.0\\r\\n\\r\\n'"
  if command -v curl > /dev/null 2>&1; then printf '%s\n' "curl -sS -i --max-time $wait http://127.0.0.1:$port$url"
  elif command -v nc > /dev/null 2>&1; then printf '%s\n' "$req | nc -w $wait 127.0.0.1 $port"
  elif command -v bash > /dev/null 2>&1; then printf '%s\n' "bash -c \"exec 3<>/dev/tcp/127.0.0.1/$port && $req >&3 && cat <&3\""
  elif command -v perl > /dev/null 2>&1; then
    printf '%s\n' "perl -MIO::Socket::INET -e '\$s = IO::Socket::INET->new(\"127.0.0.1:$port\") or die \"connect: \$!\"; print \$s \"GET $url HTTP/1.0\\r\\n\\r\\n\"; print while <\$s>'"
  elif command -v telnet > /dev/null 2>&1; then printf '%s\n' "{ $req; sleep $((took + 4)); } | telnet 127.0.0.1 $port"
  else printf '%s\n' "wget -S -O - http://127.0.0.1:$port$url"
  fi
}

daemon() {
  sleep_bin="$(command -v sleep)"
  case "$sleep_bin" in /*) ;; *) sleep_bin=/bin/sleep ;; esac
  mkdir -p "$tmp/logs"
  cat > "$tmp/daemon.yaml" <<EOF
version: "1"
logging:
  base_dir: $tmp/logs
  defaults:
    timestamp_format: iso8601
    rotation:
      max_size: "10MB"
      max_files: 2
services:
  - name: app
    command: $sleep_bin
    args:
      - "600"
    restart:
      policy: always
      delay: 1s
      max_retries: 3
EOF
  port=$((20000 + $$ % 20000))
  for _ in 1 2 3; do
    start daemon "$bin" --config "$tmp/daemon.yaml" --http "127.0.0.1:$port"
    sleep 2
    # Gone already: most likely the port was taken. Try the next one.
    [ -f "$tmp/daemon.rc" ] || break
    port=$((port + 1))
  done
  # From another system than the probe's: only the daemon supervises a process.
  {
    echo "# $os, the agent as a daemon, one service ($sleep_bin 600)"
    echo "### daemon.start | $bin --config daemon.yaml --http 127.0.0.1:$port"
    sleep 8
    if [ -f "$tmp/daemon.rc" ]; then echo "exited with $(cat "$tmp/daemon.rc") within 10 s"; else echo "running after 10 s"; fi
    echo "### exit 0"
    for path in /health /probe /metrics; do section "http$path" "$(http "$path")" $((took + 20)); done
    pid="$(cat "$tmp/daemon.pid" 2>/dev/null || echo 0)"
    "${sys}_detail" | table detail
    echo "### daemon.stop | kill -TERM $pid"
    if [ -f "$tmp/daemon.rc" ]; then
      echo "already gone, exit $(cat "$tmp/daemon.rc")"
    else
      kill -TERM "$pid" 2>/dev/null
      i=0
      while [ ! -f "$tmp/daemon.rc" ] && [ "$i" -lt 15 ]; do sleep 1; i=$((i + 1)); done
      if [ -f "$tmp/daemon.rc" ]; then echo "stopped: yes, within ${i}s, exit $(cat "$tmp/daemon.rc")"
      else echo "stopped: no, killed after ${i}s"; kill -9 "$pid" 2>/dev/null; fi
    fi
    if [ "$sys" = linux ]; then
      left="$(for d in /proc/[0-9]*; do [ "$(tr '\0' ' ' 2>/dev/null < "$d/cmdline")" = "$sleep_bin 600 " ] && echo "${d#/proc/}"; done 2>/dev/null)"
    else
      left="$(all_processes | awk -v s="$sleep_bin" '$4 == s && $5 == "600" { print $1 }')"
    fi
    echo "service processes left: ${left:-none}"
    # shellcheck disable=SC2086 # one word per pid
    [ -z "$left" ] || kill -9 $left 2>/dev/null
    echo "### exit 0"
    echo "### daemon.stdout | (what the daemon printed)"
    cat "$tmp/daemon.stdout"
    echo "### exit 0"
    echo "### daemon.stderr | (what the daemon printed)"
    cat "$tmp/daemon.stderr"
    echo "### exit 0"
  } > "$tmp/daemon.txt" 2>&1
  publish daemon.txt
}

# --- The recording -----------------------------------------------------------
began="$(now)"
note leg "$leg"
note system "$os"
note uname "$(uname -a)"
note date_utc "$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
note uid "$(id -u)"
note user "$(id)"
note limiter "$limiter"
note slow "${PE_SLOW:-0}"
# shellcheck disable=SC2012 # the mode and the owner, as the system words them
note binary.mode "$(ls -lL "$bin" | awk '{ print $1, $3, $4; exit }')"
note version "$(limited 20 "'$bin' --version" 2>&1 < /dev/null | head -1)"

# In order of value: one document between two readings, the daemon, then the
# second document (ten seconds and more after the first), the rest.
truth before
probe 1
truth after
daemon
room probe.2 && probe 2
probe_text
probe_user
probe_root
inventory
forensic

note seconds "$(($(now) - began))"
echo "probe evidence for $leg, recorded in $(($(now) - began)) s:"
ls -l "$out"
exit 0
