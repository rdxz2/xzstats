# xzstats

Minimal macOS menu bar system monitor. Plain text in the bar, one menu bar item per metric: CPU usage, CPU load, RAM, swap, disk, network. Hide any you do not need. Refresh 1 / 2 / 3 / 5 s.

```
C 12%   L 1.82   R 8.1G   S 0.5G   D 40%   ↓  9.2K ↑ 13.3K
```

## Install
Needs macOS 14+ and Xcode command line tools. No developer account needed (ad-hoc signed).

```bash
./build.sh --install   # build, copy to /Applications, launch
```

Open the menu bar item for details and **Settings…** (interval, visible metrics, network unit, launch at login).

## Dock tiles (CPU, RAM, NET)
Three small tiles inside the native macOS Dock, one per metric, each with its name, current value and a 30-minute sparkline. They are blank Dock tiles, so drag each one anywhere in the Dock like any icon, and the Dock animates it natively. Click a tile to open the dashboard.

- The Dock cannot tell blank tiles apart, so the left-most tile is always CPU, then RAM, then NET. You can spread them around the Dock, but not reorder them.
- Needs **Accessibility** (System Settings > Privacy & Security > Accessibility > xzstats) to find the tile. Settings has a button that opens the prompt.
- `build.sh` signs with a fixed requirement (bundle id only), so the grant survives rebuilds. If the toggle is on but no tile appears, the entry is stale: run `tccutil reset Accessibility local.xzstats`, then restart the app and grant again.
- Turn it off in Settings ("Show CPU, RAM, NET tiles in Dock"). That also removes the blank tiles from the Dock.

**Parked: Now Playing.** `NowPlaying.swift` is kept but not wired in, because a single tile has no room for a music card. When it comes back, foobar2000 (and any player besides Spotify and Apple Music) needs `media-control`: `brew install media-control`. Spotify and Apple Music then work through Automation permission.

## Uninstall
```bash
./uninstall.sh
```

See `CLAUDE.md` for design rules and benchmarking.
