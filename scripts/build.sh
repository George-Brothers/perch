#!/usr/bin/env bash
# Builds Perch.app into ./build. Pass --install to copy it to /Applications and open it.
set -euo pipefail
cd "$(dirname "$0")/.."

xcodebuild -project Perch.xcodeproj -scheme Perch -configuration Release \
  -destination "generic/platform=macOS" -derivedDataPath build/DerivedData build -quiet

rm -rf build/Perch.app
cp -R build/DerivedData/Build/Products/Release/Perch.app build/

# Sign with the local certificate if it exists (see scripts/make-signing-cert.sh),
# so macOS keeps Perch's Accessibility permission across rebuilds.
if security find-certificate -c "Perch Local Signing" >/dev/null 2>&1; then
  codesign --force --deep --options runtime -s "Perch Local Signing" build/Perch.app
  echo "Signed with Perch Local Signing"
fi
echo "Built build/Perch.app"

if [[ "${1:-}" == "--install" ]]; then
  # Quitting lets a move under way finish; killing Perch then could cost you the icon.
  osascript -e 'if application id "com.georgebrothers.perch" is running then quit application id "com.georgebrothers.perch"' || true
  # It takes up to five seconds over that.
  for _ in {1..80}; do pgrep -x Perch >/dev/null || break; sleep 0.1; done
  pkill -x Perch 2>/dev/null || true
  rm -rf /Applications/Perch.app
  cp -R build/Perch.app /Applications/
  open /Applications/Perch.app
  echo "Installed and opened /Applications/Perch.app"
fi
