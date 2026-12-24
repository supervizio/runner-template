#!/bin/sh
# Stand-in for the kit's script: what it does is written in the "candidate".
# It leaves on the machine what a real one leaves when it stops half-way.
while [ $# -gt 0 ]; do
  case "$1" in --from) from="$2" ;; --from-version) version="$2" ;; --to) to="$2" ;; --timeout) wait="$2" ;; *) echo "stand-in: $1?"; exit 2 ;; esac
  shift 2
done
grep -q '^stand-in for the published package$' "$from" && [ -n "$version" ] && [ -n "$wait" ] || { echo "stand-in: wrong arguments"; exit 2; }
[ -z "${GH_TOKEN:-}${GITHUB_TOKEN:-}" ] || { echo "stand-in: a token is in the environment"; exit 9; }
EXIT=0 SAY='' LEAVE=no
# shellcheck source=/dev/null
. "$to"
echo "=== $version, running, to the candidate ==="
if [ "$LEAVE" != no ]; then
  mkdir -p /usr/local/bin /etc/supervizio /var/log/supervizio
  # A program of that name. BusyBox's sleep answers to its own only.
  if [ "$(readlink -f "$(command -v sleep)" | sed 's|.*/||')" = sleep ]; then
    cp "$(readlink -f "$(command -v sleep)")" /usr/local/bin/supervizio
  else
    # shellcheck disable=SC2016 # for that script to expand
    printf '#!/bin/sh\nsleep "$1"\n' > /usr/local/bin/supervizio
  fi
  chmod 755 /usr/local/bin/supervizio
  # It keeps this script's output open, as a service may.
  /usr/local/bin/supervizio 900 &
  echo $! | tee /tmp/upgrade-leg-pid > /etc/supervizio/pid
  echo "$LEAVE" > /etc/supervizio/leave
fi
[ "$SAY" != hang ] || { sh -c 'echo $$ > /tmp/upgrade-leg-hang; sleep 900; :'; }
[ -z "$SAY" ] || echo "$SAY"
exit "$EXIT"
