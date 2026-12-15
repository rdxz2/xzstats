# xzstats

Minimal macOS menu bar system monitor (CPU usage, CPU load, RAM, swap, disk, network). Plain text only in the bar. Personal use, installed locally, ad-hoc signed (no paid developer account).

## Layout
- `GEMINI.md` is a symlink to this file. Edit `CLAUDE.md` only.
- `Package.swift`: Swift package, single executable target `xzstats`, macOS 14+, `-Osize`, no dependencies.
- `Sources/xzstats/main.swift`: app entry. `--unregister-login` flag removes the login item (used by `uninstall.sh`).
- `Sources/xzstats/Metrics.swift`: reads system stats, stores 30-minute ring-buffer history, formats text (`human()`, `Metrics.text()`).
- `Sources/xzstats/PopupController.swift`: Stats-style `NSPopover` and CoreGraphics 30-minute `GraphView` (shown for CPU, load, RAM, swap, network).
- `Sources/xzstats/StatusController.swift`: one status item per metric (clicking toggles `PopupController`), timer, sleep/lock pause.
- `Sources/xzstats/SettingsWindow.swift`: the single AppKit settings window.
- `Sources/xzstats/Settings.swift`: `Metric` enum and `UserDefaults` settings.
- `Info.plist`: bundle id `local.xzstats`, `LSUIElement` (no Dock icon).

## Commands
- Build only: `./build.sh` (output `build/xzstats.app`)
- Build, install to `/Applications` and launch: `./build.sh --install`
- Uninstall (app, login item, settings; keeps this repo): `./uninstall.sh`
- No tests. Verify by running the app and checking the bar.

## Rules for changes
- **Battery is the top priority.** Nothing may add wakeups or per-tick work without a measured reason.
  - One `DispatchSourceTimer` with leeway. Paused on sleep, display sleep and lock.
  - Sample only enabled metrics. Swap every 5s, disk every 30s.
  - Popup details and historical graphs are computed/drawn only while the popup is open.
  - No SwiftUI, Combine, Swift concurrency or third-party packages.
- **Plain text only** in the menu bar. No images, icons, graphs or custom views.
- **Fixed-width text.** Bar text uses a monospaced font and padded values (`human(..., pad: true)`, `%3.0f%%`, `%5.2f`) so the width never changes between refreshes. Keep this when adding metrics.
- **Labels** are one letter, tight to the value: `C` CPU, `L` load, `R` RAM, `S` swap, `D` disk. Network has none (the `↓ ↑` arrows are enough). Defined in `Metric.label` (`Settings.swift`). Keep them short; width is what makes macOS collapse items.
- **One status item per metric** (no separators). A short bar prevents macOS collapsing items on small/notched screens. Hidden metrics use `isVisible = false`. Settings keeps at least one metric visible, otherwise Settings becomes unreachable.
- Avoid APIs that go through XPC/IPC services. Example: `URLResourceValues` "important usage" capacity costs about 20ms per call (CacheDelete), so disk uses `statfs`.
- Network counts only `en*` interfaces (skips loopback and VPN/virtual ones, to avoid double counting). `if_data` counters are 32 bit, so use wrapping subtraction.
- Settings changes go through `StatusController.reloadSettings()`.

## Benchmarking efficiency
Always benchmark after a change that touches sampling, timers or redraws. Rules for a valid run:
- Install the build first (`./build.sh --install`), wait ~30s for startup to settle, then measure.
- Keep the menu **closed** and the Settings window closed. An open menu samples all metrics every tick and ruins the numbers.
- Measure at the default 2s interval, all metrics shown, unless testing something else. Say which settings were used.
- Don't run `sample` during a CPU-time measurement; it inflates the result.

**1. CPU time over a window (main number).** Run for 100-120s, compute CPU% = delta CPU time / seconds:
```bash
pid=$(pgrep -x xzstats); a=$(ps -o time= -p $pid); sleep 120; b=$(ps -o time= -p $pid); echo "$a -> $b"; ps -o rss= -p $pid
```
`ps` time resolution is 10ms, so use a window of 100s or more.

**2. Idle wakeups and power.** `IDLEW` is a count per interval (the `+` means it is a delta):
```bash
top -pid $(pgrep -x xzstats) -stats pid,cpu,threads,idlew,power -l 4 -s 10
```
At 2s refresh, expect about 5 wakeups per 10s from our timer. Much more means something else is waking the app.

**3. Hot spots.** Profile 10s at 1ms and look at non-idle stacks under `xzstats`:
```bash
sample $(pgrep -x xzstats) 10 1 -file /tmp/x.sample
awk '/Call graph/{p=1} p' /tmp/x.sample | grep -E "xzstats|CA::Transaction|CacheDelete" | cut -c1-200
```
The main thread should be ~99% in `mach_msg` (idle). If it shows `popUpStatusItemMenu`, the menu was open and the profile is invalid.

**Baselines (2s, all 6 metrics, M-series Mac, macOS 27):**
| Date | Change | CPU |
|---|---|---|
| 2026-12-15 | First build (disk via `URLResourceValues`) | ~1.6% |
| 2026-12-15 | Disk via `statfs` | ~0.6% (accepted for now) |
| 2026-12-15 | Per-item bar + 10m history ring buffer + popup graphs (2s, 4 metrics: CPU, RAM, swap, net; popup closed) | ~0.69% |

Remaining cost is mostly the status item text redraw (Core Animation flush) on each refresh. Ideas not yet tried: default to a 5s interval, redraw only the metrics that changed.

Add a row to the table when you change something and re-measure.
