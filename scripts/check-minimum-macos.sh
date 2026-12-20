#!/bin/sh
# Checks that the programs and libraries of a built app call no C function newer than
# macOS 14, the minimum version of the app. A program that calls one is stopped by macOS 14
# at launch ("Symbol not found"). Swift and Objective-C calls are checked by the compiler;
# this check is for the C libraries, which are configured from the SDK of the build Mac.
# Usage: scripts/check-minimum-macos.sh build/Topwork.app
set -eu
app=$1
sdk=$(xcrun --show-sdk-path)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# Functions declared in the SDK's C headers as available from macOS 15 or later.
grep -rhE -A3 "macos\(?(1[5-9]|[2-9][0-9])|__MAC_(1[5-9]|[2-9][0-9])" "$sdk/usr/include" 2>/dev/null \
    | grep -oE "\b[a-z_][a-z0-9_]*\(" | tr -d '(' | sort -u > "$work/new"

# Functions the app's binaries need at launch (weak imports may be missing).
find "$app" -type f | while read -r f; do
    file "$f" | grep -q Mach-O || continue
    nm -m "$f" | grep "(undefined)" | grep -v weak | sed -n 's/.*external _\([A-Za-z0-9_]*\).*/\1/p'
done | sort -u > "$work/used"

found=$(comm -12 "$work/new" "$work/used")
if [ -n "$found" ]; then
    echo "Functions newer than macOS 14 in $app:" >&2
    echo "$found" >&2
    exit 1
fi
echo "macOS 14: no newer C functions in $app"
