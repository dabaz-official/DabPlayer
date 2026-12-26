#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

usage() {
    cat <<'USAGE'
Usage: ./Scripts/verify.sh [step ...]

Run local verification steps from the repository root. With no arguments all
steps run in this order:
  build   swift build
  test    swift test
  tsan    swift test --sanitize=thread --filter 'RingBufferTests|ConcurrencyTests|DeckMixerTests|DeckFilterTests|DeckRateRampTests|PCMReaderTests'
  ios     generic iOS Simulator build with xcodebuild

Examples:
  ./Scripts/verify.sh
  ./Scripts/verify.sh test ios
USAGE
}

steps=()
for arg in "$@"; do
    case "$arg" in
        -h|--help)
            usage
            exit 0
            ;;
        build|test|tsan|ios)
            steps+=("$arg")
            ;;
        *)
            echo "error: unknown step '$arg'" >&2
            usage >&2
            exit 2
            ;;
    esac
done

if ((${#steps[@]} == 0)); then
    steps=(build test tsan ios)
fi

# Prefer the full Xcode toolchain when the system selection points at
# CommandLineTools, which cannot build SwiftPM packages on this machine.
if [[ -z "${DEVELOPER_DIR:-}" ]]; then
    selected="$(xcode-select -p 2>/dev/null || true)"
    if [[ "$selected" == *CommandLineTools* && -d "/Applications/Xcode.app/Contents/Developer" ]]; then
        export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
    fi
fi

echo "== Toolchain =="
xcode-select -p 2>/dev/null || true
swift --version || true
xcodebuild -version || true
if [[ -n "${DEVELOPER_DIR:-}" ]]; then
    echo "DEVELOPER_DIR=${DEVELOPER_DIR}"
fi

run_step() {
    case "$1" in
        build)
            echo "== swift build =="
            swift build
            ;;
        test)
            echo "== swift test =="
            swift test
            ;;
        tsan)
            echo "== Ring/router/facade/mixer ThreadSanitizer =="
            swift test --sanitize=thread --filter 'RingBufferTests|ConcurrencyTests|DeckMixerTests|DeckFilterTests|DeckRateRampTests|PCMReaderTests'
            ;;
        ios)
            echo "== iOS Simulator build =="
            xcodebuild \
                -scheme DabPlayer \
                -destination 'generic/platform=iOS Simulator' \
                -derivedDataPath .build/ios-derived \
                CODE_SIGNING_ALLOWED=NO \
                -quiet \
                build
            ;;
    esac
}

for step in "${steps[@]}"; do
    run_step "$step"
done

echo "== Verification complete: ${steps[*]} =="
