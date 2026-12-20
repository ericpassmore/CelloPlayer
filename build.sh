#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
app="${1:-$PWD/Cello Player.app}"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp Info.plist "$app/Contents/Info.plist"
cp Resources/AppIcon.icns "$app/Contents/Resources/AppIcon.icns"
/usr/bin/ditto Resources/Notation "$app/Contents/Resources/Notation"
xcrun swiftc -O -target "$(uname -m)-apple-macosx13.0" -module-name CelloPlayer \
    ScoreSignatures.swift Score.swift ScoreEditing.swift Synth.swift Recognition.swift PDFScoreStore.swift ScorePDF.swift \
    EngravedScore.swift ScoreEventEditor.swift CelloPlayer.swift -o "$app/Contents/MacOS/CelloPlayer"
codesign --force --sign - "$app"
