#!/bin/bash
set -euo pipefail

# Compatibility entry point: packaging now produces only a DMG.
exec "$(dirname "$0")/build-dmg.sh" "$@"
