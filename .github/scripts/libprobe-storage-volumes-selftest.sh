#!/usr/bin/env bash
# Runs libprobe-storage-volumes.sh on a hosted machine, as root, with a stand-in
# for the program it calls: the volumes are what the script says they are, the
# program is called between two readings, its verdict is kept, and the machine is
# afterwards as it was before, also when the script is stopped half way.
#
# Usage: libprobe-storage-volumes-selftest.sh --on-a-disposable-machine
# shellcheck disable=SC2016 # the dollars are jq's
set -uo pipefail
export LC_ALL=C PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

[ "${1:-}" = --on-a-disposable-machine ] || { echo "it makes and removes volumes: say --on-a-disposable-machine" >&2; exit 2; }
[ "$(id -u)" = 0 ] || { echo "it needs root" >&2; exit 2; }

script=$(cd "$(dirname "$0")" && pwd)/libprobe-storage-volumes.sh
top=$(mktemp -d "${RUNNER_TEMP:-/tmp}/volumes-selftest.XXXXXX")
fails=0
judge() { # <what> <command...>
  local what=$1
  shift
  if "$@"; then echo "ok   $what"; else echo "::error::FAIL $what"; fails=$((fails + 1)); fi
}
equal() { [ "$1" = "$2" ] || { echo "     wanted: $1"; echo "     got:    $2"; return 1; }; }

# The stand-in: notes how it was called, and does what the files beside it say.
program=$top/program
cat >"$program" <<'EOF'
#!/bin/sh
here=$(dirname "$0")
echo "$1 $2 $(basename "$3")" >>"$here/calls"
case "$1" in
  read)
    touch "$here/reading"
    [ ! -f "$here/slow" ] || sleep "$(cat "$here/slow")"
    echo '{}' >"$3" ;;
  compare)
    [ -s "$3" ] && [ -s "$4" ] && [ -s "$5" ] || exit 9
    case "$(basename "$3")" in "$(cat "$here/differs" 2>/dev/null)".*) exit 1 ;; esac ;;
esac
EOF
chmod +x "$program"

# Everything of the kind the script makes, whoever made it.
state() {
  echo "loops:"; losetup -n -O NAME,BACK-FILE | sort
  echo "blocks:"; lsblk -n -r -o KNAME,TYPE | sort
  echo "arrays:"; grep '^md' /proc/mdstat 2>/dev/null
  echo "nodes:"; find /dev/md /dev/mapper -mindepth 1 2>/dev/null | sort
  echo "groups:"; vgs --noheadings -o vg_name 2>/dev/null
  echo "pools:"; if [ -d /proc/spl/kstat/zfs ]; then zpool list -H -o name 2>/dev/null; fi
  echo "lvm devices:"; ls /etc/lvm/devices 2>/dev/null
}

scene() { # <name>: a new directory for the answers, and a stand-in without orders
  echo
  echo "== $1"
  out=$top/$1
  mkdir "$out"
  rm -f "$top/calls" "$top/reading" "$top/slow" "$top/differs"
}
fact() { # <file> <what> <jq filter> [<what to show when it fails>]
  if jq -e "$3" "$out/$1.json" >/dev/null; then
    echo "ok   $2"
  else
    echo "::error::FAIL $2"; fails=$((fails + 1))
    jq -c "${4:-.}" "$out/$1.json"
  fi
}

scene refusals
before=$(state)
bash "$script" "$out" "$program"; judge "without the word it does not start" equal 2 $?
bash "$script" --on-a-disposable-machine "$out/none"; judge "no directory, no start" equal 2 $?
judge "and nothing was touched" equal "$before" "$(state)"

# The installation has one deadline, whatever the number of packages. The script
# without its last line, `main`, and an apt-get of ours that takes too long.
scene late
sed '$d' "$script" | sed 's/INSTALL_S=180/INSTALL_S=4/' >"$top/late.sh"
mkdir "$top/stubs"
printf '#!/bin/sh\necho "$*" >>"%s/apt-calls"\ncase "$*" in update*) exit 0 ;; esac\nexec sleep 60\n' "$top" >"$top/stubs/apt-get"
chmod +x "$top/stubs/apt-get"
began=$SECONDS
# shellcheck disable=SC1091,SC2034,SC2329 # what is written above uses them
(
  . "$top/late.sh"
  PATH=$top/stubs:$PATH work=$out
  needs() { case "$1" in raid1) echo "e2evol-one :" ;; zfs) echo "e2evol-two :" ;; esac; }
  package_of() { echo "$1-package"; }
  install
  phase 20
  check_needs
) >"$out.log" 2>&1
judge "a slow mirror costs the time set for it, once" test $((SECONDS - began)) -lt 10
judge "no other package is tried after it" equal 1 "$(grep -c '^install ' "$top/apt-calls")"
judge "and each part says why it lacks" equal 2 "$(grep -Ec '^NOT MADE: (raid1|zfs): no program e2evol-(one|two): .* not installed within 4 s' "$out.log")"

scene whole
bash "$script" --on-a-disposable-machine "$out" "$program"
judge "it ends with 0" equal 0 $?
judge "the program is called between two readings, in each stage" equal \
  "read storage rebuilding.library.json,compare storage rebuilding.before.json,read storage settled.library.json,compare storage settled.before.json" \
  "$(paste -sd, "$top/calls")"
for file in rebuilding.before rebuilding.after settled.before settled.after; do
  fact "$file" "$file: every part is made" '.not_made == []' .not_made
done
array='.arrays[] | select(.part == $p)'
for file in rebuilding.before rebuilding.after; do
  fact "$file" "$file: the RAID 1 rebuilds" "\"raid1\" as \$p | $array
    | .sync_action == \"recover\" and .active_devices == 1 and .raid_devices == 2 and .spare_devices == 1
      and .mdstat_percent > 0 and .mdstat_percent < 100 and (.state | test(\"degraded, recovering\"))" .arrays
  fact "$file" "$file: the RAID 5 lacks a member" "\"raid5\" as \$p | $array
    | .active_devices == 2 and .raid_devices == 3 and .failed_devices == 1 and (.state | test(\"degraded\"))
      and ([.members[] | select(.state == \"faulty\")] | length) == 1" .arrays
  fact "$file" "$file: the thin pool is nearly full" '
    .lvm.logical[] | select(.lv_name == "pool") | (.data_percent | tonumber) > 85 and (.data_percent | tonumber) < 100' .lvm
  fact "$file" "$file: the kernel counts the same blocks" '
    (.lvm.logical[] | select(.lv_name == "pool") | .data_percent | tonumber) as $said
    | .lvm.thin_blocks | (100 * .data_used / .data_total - $said) | fabs < 0.1' .lvm
  fact "$file" "$file: a linear volume, a mirror, a thin pool and its volume" '
    [.lvm.logical[] | .lv_name + " " + .segtype] | sort
    == ["linear linear", "mirror raid1", "pool thin-pool", "thin thin"]' .lvm
  fact "$file" "$file: the encrypted disk is open" '
    .encryption[0] | .active and .type == "LUKS2" and .key_size_bits > 0 and (.cipher | length) > 0' '.encryption[0] | del(.uuid)'
  fact "$file" "$file: one device of the pool is offline" '
    .pools[0] | .health == "DEGRADED" and ([.devices[].state] | sort) == ["OFFLINE", "ONLINE"]' .pools
  fact "$file" "$file: the pool has two datasets with settings of their own" '
    [.pools[0].datasets[] | [.compression, .recordsize, .atime]] | length == 2 and .[0] != .[1]' .pools
  fact "$file" "$file: lsblk shows the arrays, the volumes and the open disk" '
    [.block[] | recurse(.children[]?) | .type] | unique | contains(["crypt", "loop", "lvm", "raid1", "raid5"])' .block
done
fact settled.after "settled: the RAID 1 is whole" "\"raid1\" as \$p | $array
  | .sync_action == \"idle\" and .active_devices == 2 and .rebuild_percent == null and (.state | test(\"degraded\") | not)" .arrays
fact settled.after "settled: the RAID 5 lacks its member still, and nothing runs" "\"raid5\" as \$p | $array
  | .active_devices == 2 and .mdstat_percent == null and .sync_speed_kib == null" .arrays
fact settled.after "settled: the encrypted disk is closed, and still encrypted" '
  (.encryption[0] | .active | not) and ([.block[] | select(.fstype == "crypto_LUKS")] | length) == 1' .block
fact settled.after "settled: the pool is whole" '.pools[0].health == "ONLINE"' .pools
judge "the rebuild moved between the two readings" jq -en \
  --slurpfile a "$out/rebuilding.before.json" --slurpfile b "$out/rebuilding.after.json" \
  '($a[0].arrays[] | select(.part == "raid1").mdstat_percent) <= ($b[0].arrays[] | select(.part == "raid1").mdstat_percent)'
judge "the answers alone are left" equal 6 "$(find "$out" -type f | wc -l)"
judge "and no directory" equal 0 "$(find "$out" -mindepth 1 -type d | wc -l)"
# The packages are installed from here on, and their modules loaded: compared
# with the state after them, not with the one before.
clean=$(state)
judge "no array, group, pool, mapping or loop device is left" test -z \
  "$(grep -E '^md|e2evol|/disk[0-9]' <<<"$clean")"

scene difference
echo settled >"$top/differs"
bash "$script" --on-a-disposable-machine "$out" "$program" >"$out.log" 2>&1
judge "a difference ends it with 1" equal 1 $?
judge "after both stages" equal 4 "$(wc -l <"$top/calls")"
judge "and the machine is as before" equal "$clean" "$(state)"

scene stopped
echo 15 >"$top/slow"
bash "$script" --on-a-disposable-machine "$out" "$program" >"$out.log" 2>&1 &
pid=$!
for ((s = 0; s < 120; s++)); do [ ! -f "$top/reading" ] || break; sleep 1; done
judge "the volumes were there when it was stopped" grep -q '^md' /proc/mdstat
kill -s TERM "$pid"
wait "$pid"
judge "stopped, it ends with 143" equal 143 $?
judge "and the machine is as before" equal "$clean" "$(state)"

# What belongs to somebody else: it refuses, and leaves it whole.
stranger() { # <what>, with $volume set to where the witness was written
  local seen
  seen=$(state)
  bash "$script" --on-a-disposable-machine "$out" "$program" >"$out.log" 2>&1
  judge "$1: it refuses" equal 2 $?
  grep '::error::' "$out.log" | sed 's/::error::/     /'
  judge "$1: it is still there" equal "$seen" "$(state)"
  judge "$1: and has its data" equal "$witness" "$(head -c 1048576 "$volume" | sha256sum)"
}
theirs() { head -c 1048576 /dev/urandom >"$top/witness"; dd if="$top/witness" of="$volume" bs=1M conv=fsync status=none; witness=$(sha256sum <"$top/witness"); }

scene strangers
truncate -s 64M "$top/s1" "$top/s2"
one=$(losetup --show -f "$top/s1") two=$(losetup --show -f "$top/s2")

mdadm --create /dev/md/stranger --run --level=1 --raid-devices=2 --metadata=1.2 --bitmap=none --assume-clean \
  "$one" "$two" >/dev/null 2>&1
udevadm settle
volume=/dev/md/stranger; theirs
stranger "an array of somebody else"
mdadm --stop /dev/md/stranger >/dev/null 2>&1; udevadm settle
mdadm --zero-superblock "$one" "$two" >/dev/null 2>&1; udevadm settle

pvcreate -y "$one" >/dev/null 2>&1 && vgcreate -y stranger "$one" >/dev/null 2>&1 &&
  lvcreate -y -W n -L 16M -n data stranger >/dev/null 2>&1
udevadm settle
volume=/dev/stranger/data; theirs
stranger "a volume group of somebody else"
vgremove -f -f -y stranger >/dev/null 2>&1; pvremove -y "$one" >/dev/null 2>&1; udevadm settle

dmsetup create e2evol_crypt --table "0 65536 linear $one 0"
udevadm settle
volume=/dev/mapper/e2evol_crypt; theirs
stranger "a mapping with one of its names"
dmsetup remove e2evol_crypt; udevadm settle

# A loop device alone is no reason to refuse: hosted machines have some. It
# must come out of a whole run untouched.
volume=$one; theirs
bash "$script" --on-a-disposable-machine "$out" >"$out.log" 2>&1
judge "a loop device of somebody else: it works beside it" equal 0 $?
judge "a loop device of somebody else: still on its file" equal "$top/s1" "$(cat "/sys/block/${one#/dev/}/loop/backing_file")"
judge "a loop device of somebody else: and has its data" equal "$witness" "$(head -c 1048576 "$one" | sha256sum)"
losetup -d "$one"; losetup -d "$two"

echo
if [ "$fails" = 0 ]; then
  rm -rf -- "$top"
  echo "self-test: every case as expected"
else
  # What a failed scene said, for the reader of the log.
  for log in "$top"/*.log; do [ ! -s "$log" ] || { echo "--- $(basename "$log")"; tail -n 40 "$log"; }; done
  echo "::error::$fails case(s) failed"
  exit 1
fi
