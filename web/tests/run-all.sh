#!/bin/sh
# run-all.sh - run every *.test.sh in this directory, one line per suite,
# then a total. Exits non-zero if any suite failed.
DIR=$(dirname "$0")
fails=0
total=0
# Suites must never append to the router's real log, and the CGIs default to it.
EXT_LOG="${EXT_LOG:-/tmp/ext_test_$$.log}"
export EXT_LOG
for t in "$DIR"/*.test.sh; do
  [ -e "$t" ] || continue
  total=$((total + 1))
  sh "$t" || fails=$((fails + 1))
done
rm -f "$EXT_LOG"
printf 'run-all: %d suites, %d failed\n' "$total" "$fails"
[ "$fails" -eq 0 ] || exit 1
