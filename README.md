# xzstats

Minimal macOS menu bar system monitor. Plain text in the bar, one menu bar item per metric: CPU usage, CPU load, RAM, swap, disk, network, battery (off by default). Hide any you do not need. Refresh 1 / 2 / 3 / 5 s.

```
C 12%   L 1.82   R 8.1G   S 0.5G   D 40%   ↓  9.2K ↑ 13.3K
```

## Install
Needs macOS 14+ and Xcode command line tools. No developer account needed (ad-hoc signed).

```bash
./build.sh --install   # build, copy to /Applications, launch
```

Click a menu bar item for its graph (2m / 1h / 24h), top processes and battery details. Click **Now** or **Avg** to change the ranking. Right-click a process to quit it or show it in Finder. The RAM value turns orange or red when macOS reports memory pressure. The battery item shows the average power use in watts, updated once a minute, with a 1-hour graph (green = plugged in, orange = 20% charge or less). The first value needs about a minute after launch. Its popup shows charge and power use for the last 1h / 24h, and which apps use the most energy (system processes are not included). Graph history is lost when the app restarts.

The popup also has **Settings…** (interval, visible metrics, graphs, network unit, launch at login).

**Parked: Now Playing.** `NowPlaying.swift` is kept but not wired in. When it comes back, foobar2000 (and any player besides Spotify and Apple Music) needs `media-control`: `brew install media-control`. Spotify and Apple Music then work through Automation permission.

## Uninstall
```bash
./uninstall.sh
```

See `CLAUDE.md` for design rules and benchmarking.
