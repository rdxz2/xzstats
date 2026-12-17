#!/bin/bash
# Remove xzstats completely. Safe to re-run. Does not touch the source repo.
set -uo pipefail

APP=/Applications/xzstats.app
ID=local.xzstats

# 1. remove the login item first (needs the app binary), then quit the app
if [[ -x "$APP/Contents/MacOS/xzstats" ]]; then
    "$APP/Contents/MacOS/xzstats" --unregister-login && echo "removed login item"
fi
if pgrep -x xzstats > /dev/null; then
    osascript -e "tell application id \"$ID\" to quit" 2> /dev/null
    sleep 1
    pkill -x xzstats 2> /dev/null
    echo "quit running app"
fi

# 2. delete the app
for p in "$APP" "$HOME/Applications/xzstats.app"; do
    [[ -e "$p" ]] && rm -rf "$p" && echo "deleted $p"
done

# 3. remove any xzstats Dock spacer tiles
/usr/bin/python3 - <<'PY'
import os, plistlib, subprocess
p = os.path.expanduser("~/Library/Preferences/com.apple.dock.plist")
if os.path.exists(p):
    with open(p, "rb") as f:
        d = plistlib.load(f)
    apps = d.get("persistent-apps", [])
    kept = [x for x in apps if x.get("tile-type") != "spacer-tile"]
    if len(kept) != len(apps):
        d["persistent-apps"] = kept
        with open(p, "wb") as f:
            plistlib.dump(d, f)
        subprocess.run(["killall", "Dock"], check=False)
        print("removed Dock spacer tiles")
PY

# 4. delete saved settings
defaults delete "$ID" 2> /dev/null && echo "deleted settings"
rm -f "$HOME/Library/Preferences/$ID.plist"

echo "done. source repo untouched; delete it yourself if you no longer need it."
