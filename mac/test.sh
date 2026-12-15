#!/bin/sh
# Swift Testing's macros ship in a separate plugin folder when only the Command Line Tools are installed.
set -e
cd "$(dirname "$0")"
plugins=/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing
if [ -d "$plugins" ] && ! xcode-select -p | grep -q Xcode.app; then
    exec swift test -Xswiftc -plugin-path -Xswiftc "$plugins" "$@"
fi
exec swift test "$@"
