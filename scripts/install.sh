#!/bin/bash
# Builds simq from this checkout (or the plugin's copy) and installs the binary and launchd agents.
#   scripts/install.sh [--workers N] [--model "iPhone 17"] [--runtime 26.5] [--no-agents]
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
# The plugin folder may be a read-only cache: build somewhere of our own.
scratch="${SIMQ_BUILD_DIR:-$HOME/Library/Caches/simq/build}"
mkdir -p "$scratch"
echo "building simq (release) from $root"
swift build -c release --package-path "$root" --scratch-path "$scratch" --product simq
exec "$scratch/release/simq" install "$@"
