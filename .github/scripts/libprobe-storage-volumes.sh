#!/usr/bin/env bash
# Makes RAID arrays, LVM volumes, an encrypted disk and a ZFS pool on files,
# writes what the system's own tools say of them, and removes everything.
#
# No hosted runner has such volumes, so what a program says about them was never
# compared with anything. Linux, root, a machine that is thrown away afterwards.
#
# Usage:
#   libprobe-storage-volumes.sh --on-a-disposable-machine <directory> [<program>]
#
# The volumes pass through two stages. In `rebuilding`, a RAID 1 rebuilds onto a
# new member, a RAID 5 lacks one, a thin pool is nearly full, an encrypted disk
# is open and a ZFS mirror has one device offline. In `settled`, the RAID 1 and
# the ZFS mirror are whole again and the encrypted disk is closed.
#
# For each stage, <directory> receives <stage>.before.json and <stage>.after.json,
# what the tools say. With a <program>, these run between and after the two:
#   <program> read storage <stage>.library.json
#   <program> compare storage <stage>.before.json <stage>.library.json <stage>.after.json
#
# What the machine has no tool or no module for is a line `NOT MADE: ...`, and an
# entry of `not_made` in the JSON: never a silent gap.
#
# WHAT IT TOUCHES. Files in a directory it creates, and the loop devices it
# attached to them: `ours` reads the kernel's own record of the file behind a
# device before each command that writes to one. It does not start on a machine
# that has an array, a volume group or a pool, whoever they belong to, nor where
# one of its names is taken. What it makes, it removes on every way out.
#
# Exit: 0 done; 1 the program failed or found a difference; 2 refused, nothing
# touched; 3 nothing at all could be made; 4 something could not be removed.
# shellcheck disable=SC2329 # what removes a volume is called through `undo`
set -uo pipefail
export LC_ALL=C PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

readonly NAME=e2evol
readonly VG=${NAME}_vg CRYPT=${NAME}_crypt POOL=${NAME}_pool
readonly MD1=/dev/md/${NAME}_r1 MD5=/dev/md/${NAME}_r5
readonly PARTS="raid1 raid5 lvm-linear lvm-mirror lvm-thin luks zfs"
# KiB/s. The new member has 96 MiB, so the rebuild lasts a minute and a half:
# longer than two readings and one run of the program.
readonly REBUILD_SPEED=1000

refuse() { echo "::error::refused, nothing touched: $*" >&2; exit 2; }
say() { echo "storage: $*"; }

# Each part of the work has its seconds, so that the whole has a bound, which the
# caller can put above it: 660 s, and 2 s more for each of 14 tools that ignore
# being stopped.
#   check, twice    20 + 20
#   install             180
#   make                 80
#   stage, twice  2 x (20 facts + 60 read + 20 facts + 10 compare) = 220
#   settle               60
#   remove               80
readonly CHECK_S=20 INSTALL_S=180 MAKE_S=80 FACTS_S=20 READ_S=60 COMPARE_S=10 SETTLE_S=60 REMOVE_S=80
until=0
phase() { until=$((SECONDS + $1)); }
in_time() { [ "$SECONDS" -lt "$until" ]; }

# A tool that hangs gets what is left to its phase, and never over a minute.
# 124 when there is nothing left, as when it was cut.
run() {
  local left=$((until - SECONDS))
  [ "$left" -gt 0 ] || return 124
  timeout -k 2 "$((left < 60 ? left : 60))" "$@" </dev/null
}
# True when the tool answered that there is no such thing. One that was cut
# answered nothing.
absent() {
  run "$@" >/dev/null 2>&1
  case $? in 0 | 124 | 137) return 1 ;; esac
}

# Eight seconds of trying: udev opens a device just when it changes.
insist() {
  local try
  for try in 1 2 3 4 5 6 7 8; do
    run "$@" >"$work/said" 2>&1 && return 0
    in_time || return 1
    [ "$try" = 8 ] || sleep 1
  done
  return 1
}

settle() { run udevadm settle --timeout=10 >/dev/null 2>&1; }

# --- What was not made ---------------------------------------------------------

not_made='[]'
declare -A missing=()
not_made() { # <part> <why>
  [ -z "${missing[$1]:-}" ] || return 0
  missing[$1]=yes
  echo "NOT MADE: $1: $2"
  not_made=$(jq -c --arg what "$1" --arg why "$2" '. + [{what: $what, why: $why}]' <<<"$not_made")
}
made() { [ -z "${missing[$1]:-}" ]; }

# The last thing a failed command said, on one line, without the work directory.
said() { tr '\n' ' ' <"$work/said" | sed "s|$work|...|g" | cut -c 1-200; }

# try <part> <command...>: false, and the part is not made, when it fails.
try() {
  local part=$1; shift
  made "$part" || return 1
  run "$@" >"$work/said" 2>&1 && return 0
  if in_time; then not_made "$part" "$1 failed: $(said)"; else not_made "$part" "no time left for $1"; fi
  return 1
}

# --- What must be removed ------------------------------------------------------

undo=()
later() { undo+=("$1"); } # <function and its words>

work="" cleaned=""
clean() {
  local i left=""
  [ -z "$cleaned" ] || return 0
  cleaned=yes
  phase "$REMOVE_S"
  trap '' HUP INT TERM
  for ((i = ${#undo[@]} - 1; i >= 0; i--)); do
    # shellcheck disable=SC2086 # a function and its words, all written here
    ${undo[i]} || left="$left ${undo[i]##* }"
  done
  if [ -n "$left" ]; then
    # The files stay: a device still reads them.
    echo "::error::not removed:$left"
    return 1
  fi
  [ -z "$work" ] || rm -rf -- "$work"
  say "everything it made is removed"
}
leave() {
  local rc=$?
  clean || rc=4
  exit "$rc"
}

# --- Loop devices --------------------------------------------------------------

# The file behind a loop device, as the kernel has it. Nothing for other devices.
backing() { cat "/sys/block/${1#/dev/}/loop/backing_file" 2>/dev/null; }

# Every device given is a loop device on a file of this run.
ours() {
  local dev
  for dev in "$@"; do
    case "$(backing "$dev")" in
      "$work"/disk*) ;;
      *) echo "::error::$dev is not a device of this run" >&2; return 1 ;;
    esac
  done
}

disks=0 loop=""
new_loop() { # <part> <MiB>: sets loop
  local file
  loop=""
  made "$1" || return 1
  disks=$((disks + 1))
  file=$work/disk$disks
  try "$1" truncate -s "$2M" "$file" || return 1
  if ! loop=$(run losetup --show -f "$file" 2>"$work/said") || [ -z "$loop" ]; then
    not_made "$1" "losetup failed: $(said)"
    return 1
  fi
  later "drop_loop $loop"
  ours "$loop"
}
drop_loop() {
  [ -n "$(backing "$1")" ] || return 0
  ours "$1" || return 1
  insist losetup -d "$1"
  # Detaching is lazy: the kernel waits for the last one to close it.
  local s
  for s in 1 2 3 4 5 6 7 8; do
    [ -n "$(backing "$1")" ] || return 0
    in_time || return 1
    [ "$s" = 8 ] || sleep 1
  done
  return 1
}

# --- RAID ----------------------------------------------------------------------

kernel_name() { basename "$(readlink -f "$1")"; }

# udev assembles an array again when it sees a member it knows, so what holds
# the members is asked of the kernel and stopped until nothing does. The members
# are of this run, and so is any array on them.
drop_array() { # <members, comma-separated>
  local members=() dev held holder s
  IFS=, read -ra members <<<"$1"
  ours "${members[@]}" || return 1
  for s in 1 2 3 4 5 6; do
    settle
    held=""
    for dev in "${members[@]}"; do
      for holder in "/sys/block/${dev#/dev/}/holders"/md*; do
        [ -e "$holder" ] || continue
        held=yes
        run mdadm --stop "/dev/${holder##*/}" >/dev/null 2>&1
      done
    done
    if [ -z "$held" ]; then
      run mdadm --zero-superblock "${members[@]}" >/dev/null 2>&1
      settle
      for dev in "${members[@]}"; do
        for holder in "/sys/block/${dev#/dev/}/holders"/md*; do [ ! -e "$holder" ] || held=yes; done
      done
      [ -n "$held" ] || return 0
    fi
    in_time || return 1
    [ "$s" = 6 ] || sleep 1
  done
  return 1
}

new_array() { # <part> <node> <level> <members...>
  local part=$1 node=$2 level=$3
  shift 3
  ours "$@" || return 1
  later "drop_array $(IFS=,; echo "$*")"
  # Members of zeros agree already: no first resync to wait for.
  try "$part" mdadm --create "$node" --run --level="$level" --raid-devices="$#" \
    --metadata=1.2 --bitmap=none --assume-clean "$@" || return 1
  settle
  [ -b "$node" ] || { not_made "$part" "mdadm made no $node"; return 1; }
}

make_raid1() {
  local first second third md
  new_loop raid1 96 || return; first=$loop
  new_loop raid1 96 || return; second=$loop
  new_loop raid1 96 || return; third=$loop
  new_array raid1 "$MD1" 1 "$first" "$second" || return
  try raid1 mdadm "$MD1" --fail "$second" || return
  insist mdadm "$MD1" --remove "$second" || { not_made raid1 "mdadm removes no failed member: $(said)"; return; }
  # This array alone, not the machine's own limit.
  md=/sys/block/$(kernel_name "$MD1")/md
  echo "$REBUILD_SPEED" >"$md/sync_speed_max" 2>"$work/said" ||
    { not_made raid1 "no limit to its speed: $(said)"; return; }
  # The third is a member from here on, and is let go with the others.
  later "drop_array $first,$second,$third"
  try raid1 mdadm "$MD1" --add "$third"
}

make_raid5() {
  local members=() i
  for i in 1 2 3; do
    new_loop raid5 48 || return
    members[i]=$loop
  done
  new_array raid5 "$MD5" 5 "${members[@]}" || return
  try raid5 mdadm "$MD5" --fail "${members[2]}"
}

settle_raid1() {
  local md
  made raid1 || return 0
  md=/sys/block/$(kernel_name "$MD1")/md
  echo system >"$md/sync_speed_max"
  while in_time; do
    [ "$(cat "$md/sync_action")" != idle ] || [ "$(cat "$md/degraded")" != 0 ] || return 0
    sleep 1
  done
  not_made raid1 "still not whole after $SETTLE_S s"
}

# --- LVM -----------------------------------------------------------------------

lvm_devices=/etc/lvm/devices/system.devices
drop_vg() {
  local s
  for s in 1 2 3 4 5; do
    ! absent vgs --noheadings -o vg_name "$VG" || return 0
    in_time || return 1
    run vgremove -f -f -y "$VG" >/dev/null 2>&1
    settle
    [ "$s" = 5 ] || sleep 1
  done
  absent vgs --noheadings -o vg_name "$VG"
}
drop_pv() { # <devices, comma-separated>
  local devices=()
  IFS=, read -ra devices <<<"$1"
  ours "${devices[@]}" || return 1
  run pvremove -f -f -y "${devices[@]}" >/dev/null 2>&1
  # The list of devices that LVM may read begins with the first group, on some.
  if [ -n "$no_lvm_devices" ]; then rm -f -- "$lvm_devices"; fi
}

lvm() { # <part> <command...>: every one of them names the group of this run
  local part=$1
  shift
  made "$part" || return 1
  try "$part" "$@"
}

make_lvm() {
  local one two part
  if new_loop lvm-linear 128 && one=$loop && new_loop lvm-linear 128 && two=$loop && ours "$one" "$two"; then
    later "drop_pv $one,$two"
    if try lvm-linear pvcreate -y "$one" "$two"; then
      later drop_vg
      try lvm-linear vgcreate -y "$VG" "$one" "$two"
    fi
  fi
  if ! made lvm-linear; then
    for part in lvm-mirror lvm-thin; do not_made "$part" "no volume group"; done
    return
  fi
  lvm lvm-linear lvcreate -y -W n -L 24M -n linear "$VG"
  lvm lvm-mirror lvcreate -y -W n --type raid1 -m 1 -L 16M -n mirror "$VG"
  lvm lvm-thin lvcreate -y --type thin-pool -L 32M --poolmetadatasize 4M -n pool "$VG" &&
    lvm lvm-thin lvcreate -y -V 64M --thinpool pool -n thin "$VG" &&
    settle && fill_thin
}

# 29 of the 32 MiB of the pool: near full, and not full, which would stop it.
fill_thin() {
  local dev=/dev/$VG/thin
  [ -b "$dev" ] || { not_made lvm-thin "no $dev"; return; }
  try lvm-thin dd if=/dev/urandom of="$dev" bs=1M count=29 conv=fsync
}

# --- Encryption ----------------------------------------------------------------

crypt_disk=""
drop_crypt() {
  [ -e "/dev/mapper/$CRYPT" ] || return 0
  insist cryptsetup close "$CRYPT"
}
make_luks() {
  new_loop luks 48 || return
  crypt_disk=$loop
  (umask 077; head -c 64 /dev/urandom >"$work/key")
  # A weak derivation on purpose: the key is thrown away in two minutes.
  try luks cryptsetup luksFormat -q --type luks2 --pbkdf pbkdf2 --pbkdf-force-iterations 1000 \
    --key-file "$work/key" "$crypt_disk" || return
  later drop_crypt
  try luks cryptsetup open --key-file "$work/key" "$crypt_disk" "$CRYPT"
}

# --- ZFS -----------------------------------------------------------------------

# On files and not on loop devices, which it would partition.
drop_pool() {
  ! absent zpool list -H -o name "$POOL" || return 0
  insist zpool destroy -f "$POOL"
}
make_zfs() {
  try zfs truncate -s 96M "$work/zfs1" "$work/zfs2" || return
  later drop_pool
  try zfs zpool create -o cachefile=none -O mountpoint="$work/pool" "$POOL" \
    mirror "$work/zfs1" "$work/zfs2" || return
  try zfs zfs create -o compression=lz4 -o recordsize=16K -o atime=off "$POOL/data" || return
  try zfs dd if=/dev/urandom of="$work/pool/data/file" bs=1M count=8 conv=fsync || return
  try zfs zpool offline "$POOL" "$work/zfs2"
}
settle_zfs() {
  made zfs || return 0
  try zfs zpool online "$POOL" "$work/zfs2" || return 0
  while in_time; do
    [ "$(run zpool list -H -o health "$POOL" 2>/dev/null)" != ONLINE ] || return 0
    sleep 1
  done
  not_made zfs "still not whole after $SETTLE_S s"
}

# --- What the system says ------------------------------------------------------

# One array. `mdadm --detail` counts and words; the kernel's own attributes are
# beside, because mdadm says no progress but a whole percentage.
array() { # <part> <node>
  local detail kernel md
  detail=$(run mdadm --detail "$2") || return
  kernel=$(kernel_name "$2")
  md=/sys/block/$kernel/md
  field() { sed -n "s/^ *$1 : *\(.*[^ ]\) *$/\1/p" <<<"$detail" | head -n 1; }
  # `Number Major Minor RaidDevice State`, then the device, which a lost member has not.
  awk '/^ *Number +Major/ { on = 1; next }
       on && NF >= 5 { dev = ""; n = NF
         if ($NF ~ /^\/dev\//) { dev = $NF; n-- }
         state = $5; for (i = 6; i <= n; i++) state = state " " $i
         print dev "\t" state }' <<<"$detail" |
    jq -Rn --arg part "$1" --arg name "$kernel" \
      --arg level "$(field 'Raid Level')" --arg state "$(field State)" \
      --arg size "$(field 'Array Size')" --arg raid "$(field 'Raid Devices')" \
      --arg active "$(field 'Active Devices')" --arg failed "$(field 'Failed Devices')" \
      --arg spare "$(field 'Spare Devices')" --arg rebuild "$(field 'Rebuild Status')" \
      --arg action "$(cat "$md/sync_action")" --arg completed "$(cat "$md/sync_completed")" \
      --arg speed "$(cat "$md/sync_speed")" --arg mismatch "$(cat "$md/mismatch_cnt")" \
      --arg mdstat "$(grep -A 3 "^$kernel : " /proc/mdstat | sed -n 's/.* = *\([0-9.]*\)%.*/\1/p')" '
      def number: capture("^(?<n>[0-9.]+)").n | tonumber;
      # `none` is no number, and a capture without a match is no answer at all: an
      # idle array would leave the list without a word.
      def maybe: first(number?, null);
      { part: $part, name: $name, level: $level, state: $state,
        size_bytes: ($size | maybe | if . then . * 1024 else null end),
        raid_devices: ($raid | maybe), active_devices: ($active | maybe),
        failed_devices: ($failed | maybe), spare_devices: ($spare | maybe),
        rebuild_percent: ($rebuild | maybe), sync_action: $action, sync_completed: $completed,
        mdstat_percent: ($mdstat | maybe), sync_speed_kib: ($speed | maybe),
        mismatch_count: ($mismatch | maybe),
        members: [inputs | split("\t") | {device: (.[0] | ltrimstr("/dev/")), state: .[1]}] }'
}

# LVM's own words, then the kernel's count of the blocks of the thin pool.
lvm_facts() {
  local vgs pvs lvs blocks
  local options=(--reportformat json --units b --nosuffix)
  vgs=$(run vgs "${options[@]}" -o vg_name,vg_size,vg_free,pv_count,lv_count "$VG") || return
  pvs=$(run pvs "${options[@]}" -o pv_name,vg_name -S "vg_name=$VG") || return
  lvs=$(run lvs "${options[@]}" \
    -o lv_name,vg_name,lv_size,segtype,data_percent,metadata_percent,lv_health_status,pool_lv "$VG") || return
  blocks=$(run dmsetup status "$VG-pool-tpool" 2>/dev/null | awk '$3 == "thin-pool" { print $5, $6 }')
  jq -n --argjson vgs "$vgs" --argjson pvs "$pvs" --argjson lvs "$lvs" --arg blocks "$blocks" '
    { groups: $vgs.report[0].vg, physical: $pvs.report[0].pv, logical: $lvs.report[0].lv,
      thin_blocks: ($blocks | if . == "" then null else
        [splits("[ /]") | tonumber]
        | {metadata_used: .[0], metadata_total: .[1], data_used: .[2], data_total: .[3]} end) }'
}

crypt_facts() {
  local status="" active=false
  if [ -e "/dev/mapper/$CRYPT" ]; then
    status=$(run cryptsetup status "$CRYPT") || return
    active=true
  fi
  field() { sed -n "s/^ *$1: *//p" <<<"$status" | head -n 1; }
  jq -n --arg name "$CRYPT" --argjson active "$active" --arg type "$(field type)" \
    --arg cipher "$(field cipher)" --arg key "$(field keysize)" --arg device "$(kernel_name "$crypt_disk")" \
    --arg uuid "$(run cryptsetup luksUUID "$crypt_disk")" '
    { name: $name, active: $active, device: $device, uuid: $uuid,
      type: ($type | if . == "" then null else . end),
      cipher: ($cipher | if . == "" then null else . end),
      key_size_bits: ($key | if . == "" then null else split(" ")[0] | tonumber end) }'
}

pool_facts() {
  local list devices sets
  list=$(run zpool list -Hp -o name,health,size,allocated,free,fragmentation,capacity,dedupratio "$POOL") || return
  devices=$(run zpool status -P "$POOL" | awk '$1 ~ /^\// { n = split($1, p, "/"); print p[n] "\t" $2 }')
  sets=$(run zfs get -Hpr -o name,property,value \
    used,available,compression,recordsize,encryption,atime,dedup,checksum "$POOL") || return
  jq -n --arg list "$list" --arg devices "$devices" --arg sets "$sets" '
    def rows: split("\n") | map(select(. != "") | split("\t"));
    def maybe: try tonumber catch null;
    ($list | rows[0]) as $l
    | { name: $l[0], health: $l[1], size_bytes: ($l[2] | maybe), allocated_bytes: ($l[3] | maybe),
        free_bytes: ($l[4] | maybe), fragmentation_percent: ($l[5] | maybe),
        capacity_percent: ($l[6] | maybe), dedup_ratio: ($l[7] | maybe),
        devices: [$devices | rows[] | {name: .[0], state: .[1]}],
        datasets: [$sets | rows | group_by(.[0])[]
          | {name: .[0][0]} + (map({key: .[1], value: .[2]}) | from_entries)] }'
}

# lsblk's own tree, of the devices of this run alone.
block_facts() {
  local tops=()
  mapfile -t tops < <(losetup -n -O NAME,BACK-FILE | awk -v w="$work/disk" 'index($2, w) == 1 { print $1 }')
  [ "${#tops[@]}" -gt 0 ] || { echo '[]'; return; }
  run lsblk -J -b -o NAME,KNAME,TYPE,SIZE,FSTYPE,RO "${tops[@]}" | jq -c .blockdevices
}

facts() { # <stage> <file>
  local arrays="" raid5="" lvm=null crypt=null pool=null block now
  now=$(date +%s.%N)
  if made raid1; then arrays=$(array raid1 "$MD1") && [ -n "$arrays" ] || return 1; fi
  if made raid5; then raid5=$(array raid5 "$MD5") && [ -n "$raid5" ] || return 1; fi
  if made lvm-linear; then lvm=$(lvm_facts) || return 1; fi
  if made luks; then crypt=$(crypt_facts) || return 1; fi
  if made zfs; then pool=$(pool_facts) || return 1; fi
  block=$(block_facts) || return 1
  jq -n --arg stage "$1" --argjson now "$now" --argjson not_made "$not_made" \
    --argjson arrays "$(jq -cs . <<<"$arrays $raid5")" --argjson lvm "$lvm" --argjson crypt "$crypt" \
    --argjson pool "$pool" --argjson block "${block:-[]}" '
    { facts: "storage", version: 1, stage: $stage, read_at: $now, not_made: $not_made,
      arrays: $arrays, lvm: $lvm, encryption: (if $crypt then [$crypt] else [] end),
      pools: (if $pool then [$pool] else [] end), block: $block }' >"$2"
}

# --- The machine ---------------------------------------------------------------

package_of() {
  case "$1" in
    mdadm) echo mdadm ;;
    lvs | dmsetup) echo lvm2 ;;
    thin_check) echo thin-provisioning-tools ;;
    cryptsetup) echo cryptsetup-bin ;;
    zpool) echo zfsutils-linux ;;
  esac
}

# What each part needs: its programs, then its modules after the colon.
needs() {
  case "$1" in
    raid1) echo "mdadm : raid1" ;;
    raid5) echo "mdadm : raid456" ;;
    lvm-linear) echo "lvs dmsetup : dm_mod" ;;
    lvm-mirror) echo "lvs dmsetup : dm_mod dm_raid raid1" ;;
    lvm-thin) echo "lvs dmsetup thin_check : dm_mod dm_thin_pool" ;;
    luks) echo "cryptsetup : dm_mod dm_crypt" ;;
    zfs) echo "zpool : zfs" ;;
  esac
}

# Installs what is missing, within INSTALL_S for everything: a slow mirror costs
# some parts, never the caller's time. `late` keeps the packages it had no time for.
late=" "
apt() { # <words of apt-get...>
  local left=$((until - SECONDS))
  [ "$left" -gt 0 ] || return 124
  timeout -k 2 "$left" apt-get "$@" >"$work/apt" 2>&1 </dev/null
}
install() {
  local part word kind packages=() modules=""
  phase "$INSTALL_S"
  for part in $PARTS; do
    kind=program
    for word in $(needs "$part"); do
      if [ "$word" = : ]; then kind=module; continue; fi
      if [ "$kind" = program ]; then
        command -v "$word" >/dev/null || packages+=("$(package_of "$word")")
      else
        run modprobe -q "$word" 2>/dev/null || modules="$modules $word"
      fi
    done
  done
  # Ubuntu keeps some modules of a cloud kernel in a package of their own.
  if [ -n "$modules" ]; then
    say "the kernel $(uname -r) has not loaded:$modules"
    packages+=("linux-modules-extra-$(uname -r)")
  fi
  mapfile -t packages < <([ "${#packages[@]}" = 0 ] || printf '%s\n' "${packages[@]}" | sort -u)
  # First: nothing is said without it.
  command -v jq >/dev/null || packages=(jq "${packages[@]}")
  [ "${#packages[@]}" -gt 0 ] || return 0
  command -v apt-get >/dev/null || return 0
  export DEBIAN_FRONTEND=noninteractive
  say "installs: ${packages[*]}"
  apt update -qq
  for word in "${packages[@]}"; do
    apt install -y -qq --no-install-recommends "$word" && continue
    if in_time; then
      say "no package $word: $(grep -s '^E: ' "$work/apt" | head -n 1)"
    else
      late="$late$word "
      say "no package $word: not installed within $INSTALL_S s"
    fi
  done
}

check_needs() {
  local part word kind lacks from
  for part in $PARTS; do
    kind=program lacks=""
    for word in $(needs "$part"); do
      if [ "$word" = : ]; then kind=module; continue; fi
      if [ "$kind" = program ]; then
        command -v "$word" >/dev/null && continue
        from=$(package_of "$word")
      else
        run modprobe -q "$word" 2>/dev/null && continue
        from=linux-modules-extra-$(uname -r)
      fi
      lacks="$lacks, no $kind $word"
      case "$late" in *" $from "*) lacks="$lacks: $from not installed within $INSTALL_S s" ;; esac
    done
    [ -z "$lacks" ] || not_made "$part" "${lacks#, } on the kernel $(uname -r)"
  done
}

# What is here already, one line each. The tools are asked, and the kernel too:
# this comes before any of them is installed as well as after.
present() {
  local path pools groups
  if [ -r /proc/mdstat ]; then awk '/^md[^ ]* :/ { print "the array " $1 }' /proc/mdstat; fi
  for path in /dev/md/"$NAME"* /dev/mapper/"$NAME"* /dev/"$VG"; do
    [ ! -e "$path" ] && [ ! -L "$path" ] || echo "$path"
  done
  for path in /sys/block/dm-*/dm/uuid; do
    if grep -qs '^LVM-' "$path"; then echo "the LVM volume $(cat "${path%uuid}name")"; fi
  done
  for path in /sys/block/loop*/loop/backing_file; do
    if grep -qs "/$NAME\." "$path"; then echo "a loop device of an earlier run"; fi
  done
  if command -v vgs >/dev/null; then
    groups=$(run vgs --noheadings -o vg_name 2>/dev/null) || echo "volume groups that vgs does not tell"
    awk 'NF { print "the volume group " $1 }' <<<"$groups"
  fi
  if [ -d /proc/spl/kstat/zfs ]; then
    for path in /proc/spl/kstat/zfs/*/; do
      [ ! -e "$path/state" ] || echo "the pool $(basename "$path")"
    done
    if command -v zpool >/dev/null; then
      pools=$(run zpool list -H -o name 2>/dev/null) && [ -z "$pools" ] || echo "a pool: ${pools:-zpool list failed}"
    fi
  fi
}

refuse_if_present() {
  local found
  found=$(present)
  [ -z "$found" ] || refuse "this machine has $(paste -sd, - <<<"$found")"
}

# --- Order of the work ---------------------------------------------------------

rc=0
stage() { # <stage> <directory> [<program>]
  local base=$2/$1 program=${3:-}
  say "stage $1"
  phase "$FACTS_S"
  facts "$1" "$base.before.json" || { echo "::error::$1: the system's tools gave no answer"; rc=1; return; }
  if [ -n "$program" ]; then
    if timeout -k 2 "$READ_S" "$program" read storage "$base.library.json" </dev/null; then :; else
      echo "::error::$1: read ended with $?"; rc=1
    fi
  fi
  phase "$FACTS_S"
  facts "$1" "$base.after.json" || { echo "::error::$1: the system's tools gave no second answer"; rc=1; return; }
  if [ -n "$program" ] && [ -s "$base.library.json" ]; then
    if timeout -k 2 "$COMPARE_S" "$program" compare storage "$base.before.json" "$base.library.json" "$base.after.json" </dev/null
    then :; else echo "::error::$1: compare ended with $?"; rc=1; fi
  fi
}

main() {
  local out program part count=0
  [ "${1:-}" = --on-a-disposable-machine ] ||
    refuse "it makes and removes volumes: say --on-a-disposable-machine first"
  [ -n "${2:-}" ] || refuse "no directory for the answers"
  [ "$(uname -s)" = Linux ] || refuse "this is $(uname -s), not Linux"
  [ "$(id -u)" = 0 ] || refuse "it needs root"
  out=$(realpath -e -- "$2") || refuse "no directory $2"
  case "$out" in *[!A-Za-z0-9_./-]*) refuse "a directory with other than letters, digits and _./- in its name" ;; esac
  program=${3:-}
  if [ -n "$program" ]; then
    program=$(realpath -e -- "$program") && [ -x "$program" ] || refuse "no program $3"
  fi
  phase "$CHECK_S"
  refuse_if_present

  work=$(mktemp -d "$out/$NAME.XXXXXX") || refuse "no work directory in $out"
  no_lvm_devices=yes
  [ ! -e "$lvm_devices" ] || no_lvm_devices=""
  trap leave EXIT
  trap 'exit 143' HUP INT TERM
  install
  command -v jq >/dev/null || { echo "NOT MADE: everything: no program jq"; exit 3; }
  phase "$CHECK_S"
  # Installing starts services, and modules bring back what was on the disks.
  settle
  refuse_if_present
  check_needs

  phase "$MAKE_S"
  make_raid5
  make_lvm
  make_luks
  make_zfs
  # Last: its rebuild runs from here.
  make_raid1
  settle
  for part in $PARTS; do ! made "$part" || count=$((count + 1)); done
  [ "$count" -gt 0 ] || { say "none of the volumes could be made"; exit 3; }
  say "made $count of $(wc -w <<<"$PARTS") parts"

  stage rebuilding "$out" "$program"
  phase "$SETTLE_S"
  settle_raid1
  settle_zfs
  if made luks; then drop_crypt || not_made luks "cryptsetup closes no $CRYPT: $(said)"; fi
  settle
  stage settled "$out" "$program"
  exit "$rc"
}

main "$@"
