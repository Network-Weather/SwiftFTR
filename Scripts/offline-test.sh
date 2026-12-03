#!/bin/bash
# Runs the offline test selection inside a sandbox that kills the process on any outbound traffic
# that is not loopback (Scripts/offline.sb). Build first: the sandbox would kill a dependency fetch.
#
#   swift build --build-tests && Scripts/offline-test.sh [swift test arguments]
set -uo pipefail
profile="$(cd "$(dirname "$0")" && pwd)/offline.sb"

# Controls, so a pass means something: the sandbox must kill a remote attempt (IPv4, IPv6, UDP)
# and must leave loopback alone.
expect() {
  local want=$1 what=$2
  shift 2
  sandbox-exec -f "$profile" "$@" >/dev/null 2>&1
  local got=$?
  if [ "$got" -ne "$want" ]; then
    echo "offline-test: control failed: $what exited $got, expected $want" >&2
    exit 2
  fi
}
expect 137 "TCP to a remote IPv4 address" /usr/bin/nc -z -w 2 192.0.2.1 443
expect 137 "TCP to a remote IPv6 address" /usr/bin/nc -z -w 2 2001:db8::1 443
expect 137 "UDP to a remote IPv4 address" /bin/sh -c 'echo x | /usr/bin/nc -u -w 1 192.0.2.1 53'
/usr/bin/nc -l 127.0.0.1 47999 >/dev/null 2>&1 &
listener=$!
trap 'kill "$listener" 2>/dev/null || :' EXIT
sleep 1
expect 0 "TCP to loopback" /usr/bin/nc -z -w 2 127.0.0.1 47999
kill "$listener" 2>/dev/null
trap - EXIT

SKIP_NETWORK_TESTS=1 PTR_SKIP_STUN=1 \
  sandbox-exec -f "$profile" swift test -c debug --skip-build --disable-sandbox "$@"
status=$?
if [ "$status" -ne 0 ]; then
  echo "offline-test: swift test exited $status. If no test reported a failure above, one" >&2
  echo "possible cause is the sandbox killing the test process for traffic that is not loopback." >&2
fi
exit "$status"
