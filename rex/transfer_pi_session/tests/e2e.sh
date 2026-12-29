#!/bin/sh
# Opt-in only. This never borrows the caller's Rex session.
set -eu
cd "$(dirname "$0")"
exec python3 live.py "$@"
