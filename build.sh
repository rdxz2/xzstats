#!/bin/bash
# Build xzstats.app into ./build. Pass --install to also copy it to /Applications and launch it.
set -euo pipefail
cd "$(dirname "$0")"

swift build -c release

rm -rf build
mkdir -p build/xzstats.app/Contents/MacOS
cp .build/release/xzstats build/xzstats.app/Contents/MacOS/
strip build/xzstats.app/Contents/MacOS/xzstats
cp Info.plist build/xzstats.app/Contents/
# Ad-hoc signature with a fixed designated requirement (bundle id only), so the Accessibility grant
# survives rebuilds. A plain ad-hoc signature pins the grant to one exact build.
codesign --force --sign - -r='designated => identifier "local.xzstats"' build/xzstats.app

if [[ "${1:-}" == "--install" ]]; then
    pkill -x xzstats || true
    rm -rf /Applications/xzstats.app
    cp -R build/xzstats.app /Applications/
    open /Applications/xzstats.app
    echo "installed and launched /Applications/xzstats.app"
fi
