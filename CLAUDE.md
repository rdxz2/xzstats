# xzstats

Minimal macOS menu bar system monitor (CPU usage, CPU load, RAM, swap, disk, network). Personal use, installed locally, ad-hoc signed (no paid developer account).

## Layout
- `GEMINI.md` is a symlink to this file. Edit `CLAUDE.md` only.
- `Package.swift`: Swift package, single executable target `xzstats`, macOS 14+, `-Osize`, no dependencies.
- `Sources/xzstats/main.swift`: app entry. `--unregister-login` flag removes the login item (used by `uninstall.sh`).
- `Sources/xzstats/Metrics.swift`: reads system stats, stores 2-minute ring-buffer history, formats text (`human()`, `Metrics.text()`).
- `Sources/xzstats/TopProcesses.swift`: samples per-process CPU/RAM (`ps`) and network (`nettop`) in the background (every `min(60s, topInterval)` over a rolling `topInterval` window), computes top-10 Avg, P90, and Share/%RAM, and re-ranks on every sample (plus manual refresh). `Settings.topInterval` is the window length only ("Top 10 window", default 1800s / 30m).
- `Sources/xzstats/PopupController.swift`: unified dashboard `NSPopover` showing all enabled metrics in a 2-column grid (2-minute CoreGraphics `GraphView` + top-10 `Process`/`Avg`/`P90`/`Share` or `%RAM` table for CPU, load, RAM, network) with a manual refresh button. Stacked share columns mirror the table: same rows, order and colors, the rest is gray Other.
- `Sources/xzstats/NowPlaying.swift`: PARKED, compiled but not wired in. Now Playing monitor: `media-control` CLI stream (`brew install media-control`; **required to detect foobar2000**), `DistributedNotificationCenter` + startup AppleScript query (Spotify, Apple Music; needs Automation permission), weak foobar2000 fallback, transport controls.
- `Sources/xzstats/Sparkline.swift`: 2-minute sparkline series builder and CoreGraphics drawer for menu bar items.
- `Sources/xzstats/StatusController.swift`: per-metric fixed-width `NSStatusItem`s (Cmd-draggable via `autosaveName`, optional 28×16 sparkline next to text, click opens that metric's `PopupController`), timer, sleep/lock pause.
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
  - Sample only enabled metrics. Swap every 5s, disk every 30s, top processes every `min(60s, topInterval)` in background (tables re-ranked on each sample, no extra timer).
  - Popup details and historical graphs are computed/drawn only while the popup is open.
  - No SwiftUI, Combine, Swift concurrency or third-party packages.
- **Fixed-width text.** Bar text uses a monospaced font and padded values (`human(..., pad: true)`, `%3.0f%%`, `%5.2f`) so the width never changes between refreshes. Keep this when adding metrics.
- **Labels** are one letter, tight to the value: `C` CPU, `L` load, `R` RAM, `S` swap, `D` disk. Network has none (the `↓ ↑` arrows are enough). Defined in `Metric.label` (`Settings.swift`). Keep them short; width is what makes macOS collapse items.
- **Per-metric status items** with precomputed fixed `statusItem.length` and `autosaveName` (`xzstats.<metric>`) so each metric can be Cmd-dragged independently. Optional 28×16 sparkline image (`Settings.menuBarGraphs`) sits to the right of the text for all metrics except Disk. Clicking an item toggles `PopupController` for that metric. Settings keeps at least one metric enabled, otherwise Settings becomes unreachable.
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
| 2026-12-15 | 30m history + top-10 processes (30m fixed refresh + manual refresh, 2s, 4 metrics) | ~0.86% (sample; 0% top-10 between 30m ticks, +9 idlew/5s) |
| 2026-12-15 | 1m background top-10 sampling (30m rolling Avg + P90, 30m fixed publish + manual refresh; 2s, 4 metrics) | +5 idlew/10s, 80MB RSS (~1.7% window incl. 1m samples; ~0.07% child cost) |
| 2026-12-15 | Single compact fixed-width item (`·` sep) + idle net clamp <1KB/s (2s, 4 metrics, incl. 1m top-10) | ~1.47% (120s window; 0.6–0.7% between 1m samples), 92MB RSS |
| 2026-12-17 | Floating Dock pills (3-metric always-on sparklines + Now Playing music pill, 2s) | ~0.19% (31s window, 0.1–0.2% in `top`), 82MB RSS |
| 2026-12-17 | Per-metric menu bar items + 28×16 sparklines + 3 Dock tiles (2s, 4 menu bar metrics: CPU, RAM, swap, net; incl. 1m top-10) | ~1.34% (100s window, `0:00.74 -> 0:02.08`), 79MB RSS |
| 2026-12-28 | Per-column leader slice in share charts (2s, 3 menu bar metrics: CPU, RAM, net; popup closed, incl. 1m top-10) | ~2.1% (100s window, `0:02.76 -> 0:04.86`; even across 20s slices, old build not re-measured), 82MB RSS |
| 2026-12-28 | Share charts mirror all table rows, leader slice removed (2s, 3 menu bar metrics: CPU, RAM, net; popup closed, incl. 1m top-10) | ~0.84% (85s window, `0:00.30 -> 0:01.01`), 84MB RSS |
| 2026-12-28 | Tables and share charts re-rank on every 1m sample (2s, 3 menu bar metrics: CPU, RAM, net; popup closed) | ~0.91% (100s window, `0:00.44 -> 0:01.35`), 83MB RSS |

Remaining cost is mostly the status item text redraw (Core Animation flush) on each refresh. Ideas not yet tried: default to a 5s interval, redraw only the metrics that changed.

Add a row to the table when you change something and re-measure.
