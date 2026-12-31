#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
[[ "$(uname -m)" == arm64 ]] || { echo "Apple Silicon macOS required for this release."; exit 1; }
export MACOSX_DEPLOYMENT_TARGET=26.0
mkdir -p build
B="$(mktemp -d "$PWD/build/work.XXXXXX")"
trap 'rm -rf "$B"' EXIT
A="$B/Pablo Sound.app"
mkdir -p "$A/Contents/MacOS" "$A/Contents/Resources"
cp Resources/Info.plist "$A/Contents/Info.plist"
xcrun actool --compile "$A/Contents/Resources" --output-format human-readable-text --warnings --errors --notices --output-partial-info-plist "$B/partial.plist" --app-icon AppIcon --platform macosx --minimum-deployment-target 26.0 --target-device mac --development-region es Resources/AppIcon.icon
python3 - "$A/Contents/Info.plist" "$B/partial.plist" <<'PLIST'
import plistlib,sys
from pathlib import Path
p,q=map(Path,sys.argv[1:]);v=plistlib.loads(p.read_bytes());v.update(plistlib.loads(q.read_bytes()));p.write_bytes(plistlib.dumps(v))
PLIST
xcrun swiftc -swift-version 5 -O  Sources/Sound.swift -o "$A/Contents/MacOS/PabloSound"
codesign --force --sign - "$A"
codesign --verify --deep --strict "$A"
"$A/Contents/MacOS/PabloSound" --matrix-test
"$A/Contents/MacOS/PabloSound" --diagnostic-test
"$A/Contents/MacOS/PabloSound" --reconnect-test
ZIP="$PWD/build/PabloSound-0.6.12-arm64.zip"
rm -f "$ZIP"
ditto -c -k --norsrc --noextattr --noqtn --keepParent "$A" "$ZIP"
unzip -tq "$ZIP"
shasum -a 256 "$ZIP"
echo "Ad-hoc signed, not notarized: $ZIP"
