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

Open the menu bar item for details and **Settings…** (interval, visible metrics, graphs, network unit, launch at login).

**Parked: Now Playing.** `NowPlaying.swift` is kept but not wired in. When it comes back, foobar2000 (and any player besides Spotify and Apple Music) needs `media-control`: `brew install media-control`. Spotify and Apple Music then work through Automation permission.

## Uninstall
```bash
./uninstall.sh
```

See `CLAUDE.md` for design rules and benchmarking.
