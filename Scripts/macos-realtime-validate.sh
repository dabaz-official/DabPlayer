#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

if [[ -z "${DEVELOPER_DIR:-}" ]]; then
    selected="$(xcode-select -p 2>/dev/null || true)"
    if [[ "$selected" == *CommandLineTools* && -d "/Applications/Xcode.app/Contents/Developer" ]]; then
        export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
    fi
fi

echo "== Host =="
sw_vers || true
uname -m || true
system_profiler SPAudioDataType 2>/dev/null | sed -n '1,80p' || true

echo "== macOS realtime validation =="
export DABPLAYER_MAC_REALTIME_VALIDATION=1
swift test --filter MacRealtimeValidationTests
