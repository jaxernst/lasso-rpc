#!/usr/bin/env sh
# Live routing comparison on Ethereum mainnet. See `scripts/trial/live.sh --help` and README.md.
exec node "$(dirname "$0")/live.mjs" "$@"
