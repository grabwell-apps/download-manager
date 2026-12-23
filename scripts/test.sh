#!/bin/zsh
# Runs the unit tests. If Xcode is installed but not set up yet (licence not accepted),
# falls back to the Command Line Tools and points the compiler at their Swift Testing plugin.
set -euo pipefail
cd "$(dirname "$0")/.."
CLT=/Library/Developer/CommandLineTools
if [ -z "${DEVELOPER_DIR:-}" ] && ! swift --version >/dev/null 2>&1 && [ -d $CLT ]; then
  export DEVELOPER_DIR=$CLT
fi
# At most BUILD_JOBS compilers at once (default 2), so building the tests doesn't take over the Mac.
JOBS="${BUILD_JOBS:-2}"
if [ "${DEVELOPER_DIR:-}" = "$CLT" ]; then
  swift test -j "$JOBS" -Xswiftc -plugin-path -Xswiftc $CLT/usr/lib/swift/host/plugins/testing "$@"
else
  swift test -j "$JOBS" "$@"
fi
# Browser extension logic (stubbed browser API), when Node is available.
NODE=$(command -v node || true)
[ -z "$NODE" ] && [ -x /opt/homebrew/opt/node@26/bin/node ] && NODE=/opt/homebrew/opt/node@26/bin/node
if [ -n "$NODE" ]; then "$NODE" --test Extensions/tests/*.test.js; else echo "Node not found: skipped the extension tests"; fi
