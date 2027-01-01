#!/usr/bin/env bash
exec "$(cd "$(dirname "$0")" && pwd)/test-install.sh" --shard 3/3 "$@"
