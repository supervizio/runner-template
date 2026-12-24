#!/bin/sh
# Stand-in for the kit's uninstall.sh. LEAVE=files or LEAVE=process in the
# "candidate" makes it one that leaves something.
[ "$*" = --remove-data ] || exit 2
leave="$(cat /etc/supervizio/leave 2>/dev/null)"
[ "$leave" = process ] || kill -9 "$(cat /etc/supervizio/pid)" 2>/dev/null
rm -rf /usr/local/bin/supervizio /var/log/supervizio
[ "$leave" = files ] || rm -rf /etc/supervizio
