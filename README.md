# xzstats

Minimal macOS menu bar system monitor. Plain text in the bar: CPU usage, CPU load, RAM, swap, disk, network. Refresh 1 / 2 / 3 / 5 s.

```
  12% │  1.82 │   8.1G │   0.5G │  40% │ ↓  9.2K ↑ 13.3K
```

## Install
Needs macOS 14+ and Xcode command line tools. No developer account needed (ad-hoc signed).

```bash
./build.sh --install   # build, copy to /Applications, launch
```

Open the menu bar item for details and **Settings…** (interval, visible metrics, network unit, launch at login).

## Uninstall
```bash
./uninstall.sh
```

See `CLAUDE.md` for design rules and benchmarking.
