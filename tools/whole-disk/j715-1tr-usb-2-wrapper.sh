#!/bin/sh
# SPDX-License-Identifier: MIT
# Numbered Step 2/3 wrapper for macOS paired 1TR Recovery Terminal.
# Resolves its own USB directory via shell builtins and execs `go` with all args.
#
# Usage in paired 1TR Recovery Terminal:
#   sh /Volumes/AURORA1TR/2-RUN-IN-1TR.sh [--preflight | --gui | --volume <NAME> | --no-reboot]

set -u
_self="$0"
case "$_self" in
    /*) ;;
    */*) _self="${PWD}/${_self}" ;;
    *) _self="${PWD}/${_self}" ;;
esac
case "$_self" in
    */*) SELF_DIR="${_self%/*}" ;;
    *) SELF_DIR="$PWD" ;;
esac
[ -n "$SELF_DIR" ] || SELF_DIR="/"
if [ -d "$SELF_DIR" ]; then
    SELF_DIR="$(cd "$SELF_DIR" && pwd)"
fi
exec sh "${SELF_DIR}/go" "$@"
