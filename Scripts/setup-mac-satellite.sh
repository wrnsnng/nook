#!/bin/zsh
set -euo pipefail

# Prepares a fresh Mac to build and test Nook: an Amp Mac satellite, once per
# satellite, or any clean Mac. Installs the XcodeGen release CI pins, checked
# against its SHA-256, puts it on PATH for later zsh sessions, and fetches the
# pinned speaker separation models. Running it again skips finished steps.
#
# The version and checksum must match .github/workflows/ci.yml: other XcodeGen
# versions order the project file differently, and CI rejects any difference
# (AGENTS.md rule 1). Scripts/Tests/test_setup_mac_satellite.py fails when they
# drift apart.
#
# Usage:
#   Scripts/setup-mac-satellite.sh

SCRIPT_DIR="${0:A:h}"

XCODEGEN_VERSION="2.46.0"
XCODEGEN_SHA256="4d9e34b62172d645eed6457cac13fc222569974098ef4ee9c3368bedf0196806"
XCODEGEN_ROOT="$HOME/.nook-tools/xcodegen-$XCODEGEN_VERSION"
XCODEGEN_BIN="$XCODEGEN_ROOT/xcodegen/bin"

if [[ $# -ne 0 ]]; then
  echo "Usage: Scripts/setup-mac-satellite.sh" >&2
  exit 64
fi

if [[ ! -x "$XCODEGEN_BIN/xcodegen" ]]; then
  echo "Installing XcodeGen $XCODEGEN_VERSION"
  staging=$(/usr/bin/mktemp -d)
  trap '/bin/rm -rf "$staging"' EXIT
  /usr/bin/curl --fail --silent --show-error --location --proto '=https' --tlsv1.2 \
    "https://github.com/yonaskolb/XcodeGen/releases/download/$XCODEGEN_VERSION/xcodegen.zip" \
    --output "$staging/xcodegen.zip"
  if ! echo "$XCODEGEN_SHA256  $staging/xcodegen.zip" | /usr/bin/shasum -a 256 --check --status; then
    echo "The downloaded XcodeGen does not match the pinned checksum." >&2
    exit 1
  fi
  /usr/bin/unzip -q "$staging/xcodegen.zip" -d "$staging/unpacked"
  /bin/mkdir -p "${XCODEGEN_ROOT:h}"
  /bin/rm -rf "$XCODEGEN_ROOT"
  /bin/mv "$staging/unpacked" "$XCODEGEN_ROOT"
fi

# zsh reads ~/.zshenv for every shell, including the non-interactive ones Amp's
# mac_shell starts, so later commands find `xcodegen` without a full path.
path_line="export PATH=\"$XCODEGEN_BIN:\$PATH\""
if ! /usr/bin/grep -Fqx "$path_line" "$HOME/.zshenv" 2>/dev/null; then
  print -r -- "$path_line" >> "$HOME/.zshenv"
fi
"$XCODEGEN_BIN/xcodegen" --version

"$SCRIPT_DIR/fetch-diarization-models.sh"

# Releases need stable Xcode 27 (docs/OPERATIONS.md). Show which one builds
# here, so a beta or release candidate selected by default is noticed.
/usr/bin/xcodebuild -version
