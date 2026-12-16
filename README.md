# exepert-vitals

A small Windows monitor that shows every metric of a running app's whole
process tree, written in [Zig](https://ziglang.org) with
[dvui](https://github.com/david-vanderson/dvui) on Direct3D 11. Built to
make [EXEPERT Desktop](https://exepert.com) light: point it at an app, watch
the tree, and export one JSON report to hand to an agent.

![exepert-vitals watching EXEPERT Desktop in the EXEPERT theme, Tactile depth](docs/media/window.png)

*Watching EXEPERT Desktop (Stable) on the author's PC, in the EXEPERT theme
with Tactile depth: the app and its WebView2 processes, 36 renderers folded
into one row.*

## What it shows

**The app's process tree.** You pick the target by image name, by PID, or by
clicking a window. Child processes are grouped under it through their parent
PID, with a check that the parent is older than the child (PIDs are reused).
Helpers are labelled from their image and Chromium `--type=`:

- WebView2 browser, renderer, GPU, utility and crashpad processes;
- CEF helpers;
- Bun, Node and ConPTY (`conhost`/`OpenConsole`) hosts;
- shells.

For every process in the tree:

| Metric | Source |
|---|---|
| CPU % (share of all logical processors, as Task Manager shows it) | kernel + user time from `NtQuerySystemInformation(SystemProcessInformation)` |
| Private working set, working set, commit (`PrivateUsage`) | `K32GetProcessMemoryInfo` with `PROCESS_MEMORY_COUNTERS_EX2` |
| Threads, handles, page faults/s, I/O read/write bytes/s | `SystemProcessInformation` |
| Wake-ups/s | the change in all its threads' context switches, thread by thread |
| GPU dedicated and shared memory, GPU engine % | the kernel's graphics statistics (`D3DKMTQueryStatistics`): bytes the process committed in local and aperture segments, and running time per engine node, summed per engine type with the busiest type shown |

**GPU numbers and PDH.** The engine % and shared memory match PDH's
`\GPU Engine` and `\GPU Process Memory` counters within a point or two.

Dedicated memory is what the process itself committed in video memory, the
same figure DXGI reports as its local-memory usage. PDH's `Dedicated Usage`
also counts allocations the process has opened from other processes, so it
reads higher for a compositor. For EXEPERT Desktop's WebView2 GPU process
this was 170 MB here against 526 MB in PDH. Summed over a process tree, the
committed figure does not count a shared allocation twice.

v0.1.1 read PDH, which costs about 4.5 MB of memory once loaded.

**The system.**

- Commit charge against the commit limit.
- Page file size and how much of it is in use.
- Free space on each fixed drive (read every 10 s).
- The top 10 processes by private memory.

**Explorer leak watch.** Explorer's private bytes are fitted to a line over
the last 10 minutes and shown as MB/min. The panel turns red above 5 MB/min.

**App frames (optional).** Give it the file that holds the stderr of a GPUI
build of EXEPERT Desktop run with `EXEPERT_FRAME_TRACE=1`. It follows that
file and shows:

- the UI thread's load;
- each window's draws/s;
- each window's mean, p95 and max draw time.

Rune's inspector pipe is a stub (`src/rune_pipe.zig`) until its format is
fixed.

**Its own row.** The monitor measures itself the same way, next to the
budgets below.

## Themes, depth and Settings

The look follows [OpenCode](https://github.com/anomalyco/opencode-rune)'s
desktop app (on [Rune](https://github.com/anomalyco/rune)): surfaces in
layers that get lighter as they rise, cards raised with a lit top edge and a
drop shadow, wells pressed in, and buttons that work like keys.

![Four of the 34 themes: Tokyo Night light, Catppuccin, Gruvbox and Nord light](docs/media/themes.png)

**34 themes**, each in a dark and a light mode:

- **EXEPERT**, lime on near-black (the default);
- **OpenCode Desktop**, from its v2 colour tokens;
- the **32 themes of OpenCode's terminal UI**: Aura, Ayu, Carbonfox, three
  Catppuccins, Cobalt2, Cursor, Dracula, Everforest, Flexoki, GitHub,
  Gruvbox, Kanagawa, Material, Matrix, Mercury, Monokai, Night Owl, Nord,
  One Dark, OpenCode, Orng, Osaka Jade, Palenight, Rosé Pine, Solarized,
  Synthwave '84, Tokyo Night, Vercel, Vesper and Zenburn.

The 32 come from OpenCode's theme files (MIT) through
`tools/gen-themes.mjs`, pinned to one commit. Every palette is checked when
the tests run:

- text has a contrast of at least 4.5:1, muted text 3.2:1, and the accent
  and chart colours 3:1, on the cards and on the canvas; colours that fall
  short are lifted;
- the layers rise in brightness;
- the GPU and wake-up chart colours are kept apart from the accent.

![The three depth levels: Tactile, Soft and Flat](docs/media/depth.png)

**Three depth levels:**

| Level | What it does |
|---|---|
| **Tactile** (the default) | deeper bevels and shadows; keys sink 2 px when pressed |
| **Soft** | OpenCode's own values: a 1 px sink, subtle edges and shadows |
| **Flat** | no gradients, bevels or shadows |

All three levels cost the same memory: each card, key or meter is one
triangle mesh, drawn in one call (see [Budgets, measured](#budgets-measured)).

**Settings** open from the gear or with **Ctrl+,** (Escape closes them).
Every change applies at once.

![The Settings window: Appearance, with the theme gallery](docs/media/settings.png)

| Section | Settings |
|---|---|
| Appearance | theme (a gallery, each card drawn in its own theme, with search); Dark, Light or Follow Windows; depth; density (comfortable or compact); text size, 90–130%; reduce motion |
| Sampling | interval: 0.5, 1, 2 or 5 s; GPU statistics; renderer, WARP or hardware (applies at the next start); folding of same-kind helpers |
| Alerts | the Explorer leak threshold: 2, 5, 10 or 20 MB/min |
| Window | always on top; remember position and size |
| About | version, theme source, the settings file; reset to defaults |

Settings are saved to `%APPDATA%\exepert-vitals\settings.json` half a second
after the last change. Follow Windows reads `AppsUseLightTheme` from the
registry, and follows it when it changes.

## Install

Download `exepert-vitals-vX.Y.Z-windows-x86_64.zip` from
[Releases](https://github.com/exepert-ai/exepert-vitals/releases).

1. Check it against `SHA256SUMS`:

   ```powershell
   (Get-FileHash .\exepert-vitals-v0.2.1-windows-x86_64.zip -Algorithm SHA256).Hash
   ```

2. Unzip it anywhere and run `exepert-vitals.exe`.

It is one portable exe, with no installer. Its settings are kept in
`%APPDATA%\exepert-vitals\settings.json`. The exe is not code-signed yet, so
SmartScreen may ask once. It runs on Windows 10 and 11, x64.

## Use it

### The window

```powershell
exepert-vitals.exe --name exepert-desktop.exe
```

Or start it with no arguments. Then type a name or PID and press **Watch**.
**Pick window** watches the app of the next window you click; a right-click
cancels.

**Export JSON** writes the recorded history (up to 10 minutes) to
`Documents\exepert-vitals\vitals-<target>-<time>.json`. **Copy path** puts
that file's path on the clipboard.

### The command line

```powershell
# One snapshot, as a table or as JSON (rates are over one second).
exepert-vitals.exe once --name exepert-desktop
exepert-vitals.exe once --pid 1234 --json

# Record a minute at 1 Hz into a report for an agent.
exepert-vitals.exe record --name exepert-desktop --seconds 60 --out report.json

# Which threads of a process wake up, and where they started.
exepert-vitals.exe threads --pid 1234 --seconds 5
```

Other options:

- `--frame-trace <file>`: follow a GPUI frame trace.
- `--no-gpu`: skip the GPU statistics.
- `--interval-ms <n>`: change the sampling interval.
- `--renderer warp|hardware`: choose how the window is drawn.

`--no-gpu`, `--interval-ms` and `--renderer` win over the saved settings for
the run they are given on, and are not saved.

The exit code is 3 when the target is not running, and the JSON is still
written.

A real `threads` run against EXEPERT Desktop while it sat idle:

```text
pid 60320: 135 threads, 1346.5 wake-ups/s over 3 s
      TID    WAKE/s CPU ms/s  WAITING ON     START MODULE                 NAME
    59816     361.4   117.97  WrUserRequest  exepert-desktop.exe          main
    63068     219.0     0.00  UserRequest    exepert-desktop.exe          VSyncProvider
    69680     216.3     0.00  WrQueue        ntdll.dll
```

### The JSON report

`record` and **Export JSON** write `exepert-vitals/report/1`
([schema](docs/report.schema.json)). It starts with a `summary`:

- p50, p95, max, min, mean and last for each tree metric;
- the same for each process, the system, Explorer and the monitor itself;
- the frame trace, when one was followed.

The full `series` comes after the summary, so an agent can read the top and
stop. `once --json` writes `exepert-vitals/snapshot/1`
([schema](docs/snapshot.schema.json)).

Units are in the key names (`_bytes`, `_per_s`, `_pct`, `_ms`). A value that
was not available is `null`. To check a file:

```powershell
python -m pip install jsonschema
python scripts/validate-report.py report.json
```

## Budgets, measured

The monitor holds itself to these budgets. The figures below are for v0.2.1
(ReleaseSmall), at the default Tactile depth unless a row says otherwise.
They were measured on the author's PC:

- Windows 11 26H2, 32 logical processors, 128 GB RAM, GeForce RTX 3060;
- about 610 processes and 17,000 threads running;
- EXEPERT Desktop Stable running with 43 processes.

The monitor's memory moves by about 2 MB from one run to the next, so each
memory figure is a median over copies running at the same time: three
copies of each build, twice with no target (six in all) and once watching
EXEPERT. A second `exepert-vitals record` instance measured each copy over
2 minutes, after a 2-minute warm-up (WARP's memory settles only after about
a minute). v0.1.2 and 0.2.0 ran alongside, for comparison.

| Budget | Target | Measured |
|---|---|---|
| exe size | under 2 MB | **2,031,104 bytes** (1.94 MiB, baseline x86-64) |
| idle private memory, no target | under 15 MB | 17.6 MB commit, **14.1 MB** private working set (median) |
| idle private memory, watching EXEPERT (43 processes), GPU statistics on | under 15 MB | 21.3 MB commit, 16.7 MB private working set (median) |
| sampling | 1 Hz | every 0.99–1.00 s; a sample takes 11–20 ms here |
| wake-ups while minimised | 0 | **0/s** (p50, p95 and max over 60 s, 0% CPU) |
| redraw only on change | yes | one frame per sample, plus input and hover and press animations; none while minimised |

| Median commit / private working set | No target | Watching EXEPERT |
|---|---|---|
| v0.1.2 (no depth) | 19.1 / 13.5 MB | 21.1 / 16.4 MB |
| 0.2.0, Tactile | 21.3 / 16.6 MB | 25.4 / 19.7 MB |
| **0.2.1, Tactile** | **17.6 / 14.1 MB** | **21.3 / 16.7 MB** |
| 0.2.1, Flat | 17.2 / 13.1 MB | |

**Depth costs no memory now.** In 0.2.0 each card, key, switch and meter
was three to six of dvui's fills, each its own draw call, with a texture for
every gradient. 0.2.1 draws each one as a single triangle mesh, its
gradients in vertex colours (`src/depth.zig`). That gave back about 4 MB of
commit and 2.5 MB of private working set, and Tactile and Flat now measure
within the run-to-run spread of each other. (0.2.0's README compared single
runs.)

Task Manager's Memory column is the private working set: it is under 15 MB
with no target and just over it while watching EXEPERT. The commit is over
15 MB in steady state, so **the idle-memory budget is not met there**, as in
v0.1.2.

- **First minute.** Commit is 12–13 MB.
- **After about a minute.** Direct3D's software rasteriser (WARP) grows its
  own pools to about 8 MB more, and keeps them for most of each second.
  `IDXGIDevice3::Trim`, `Flush`, a lower frame latency and a delayed trim did
  not change that.
- **The hardware renderer** stays flat, but at 59 MB.

### How it stays small

- **No `std.Io.Threaded`.** The window and CLI use Win32 handles directly. A
  tiny `std.Io` with only a clock and sleep (`src/sys.zig`) feeds dvui and
  `std.debug`. That saves about 470 KB of exe.
- **WARP by default.** The window is drawn by Direct3D 11's software
  rasteriser, so no GPU driver is loaded into the monitor. With the window
  empty, on the RTX 3060:

  | Renderer | Commit | Threads | Wake-ups |
  |---|---|---|---|
  | WARP | 11.8 MB | 7 | — |
  | Hardware D3D11 | 56.9 MB | 43 | the NVIDIA driver thread alone woke 65 times a second |

  WARP also means the monitor does not touch the GPU it measures. Use
  `--renderer hardware` for the driver instead.
- **No PDH.** GPU statistics come from `D3DKMTQueryStatistics` in gdi32,
  which is loaded anyway. PDH's GPU counters cost about 4.5 MB.
- **Trimming when idle.** dvui's DX11 backend makes new buffers for every
  draw call. Before the loop sleeps (and when minimised) the monitor calls
  `IDXGIDevice3::Trim`, which gives back what Direct3D will release.
- **One frame per change.** The message loop blocks in
  `MsgWaitForMultipleObjectsEx` until input, the next sample or a dvui
  animation needs a frame. While minimised it sleeps in `WaitMessage`: no
  sampling, no drawing, no timers.
- **Freed between samples.** The kernel's process list (about 1.5 MB) is
  freed after each sample.
- **Few draw calls.** 33 WebView2 renderers fold into one row, and each
  card, key, switch, meter and sparkline is one triangle mesh, with its
  gradients in vertex colours rather than textures.

Shell add-ons that inject into every process (Windhawk and Start11 on the
author's PC) add a thread and some memory to the monitor too.

### Accuracy

The monitor was checked against the sources Task Manager reads, across all 40
processes of EXEPERT Desktop:

- `\Process(*)\Working Set - Private` for the Memory column;
- commit size;
- working set.

The worst difference was **1.01%**. The tree's private working set was
4,154.8 MB against Task Manager's 4,159.0 MB.

## Build

You need Zig **0.17.1** and nothing else: no SDL, no Visual Studio. The build
fetches dvui and its dependencies, pinned by hash in `build.zig.zon`.

```powershell
zig build test                                    # unit tests
zig build                                         # debug build, zig-out\bin
zig build -Doptimize=ReleaseSmall --prefix dist   # the released exe
```

To keep Zig's caches off the system drive, set `ZIG_GLOBAL_CACHE_DIR`,
`ZIG_LOCAL_CACHE_DIR` and `ZIG_LOCAL_PKG_DIR`.

CI builds and tests on GitHub's hosted `windows-latest`. It also checks the
exe size budget and validates the JSON exports against the schemas. Pushing
a `v*` tag publishes a release with the zip and `SHA256SUMS`.

### Layout

| Path | What |
|---|---|
| `src/sampler.zig` | one sample of the tree, the system and the monitor |
| `src/kmt.zig` | GPU memory and engine use per process (`D3DKMTQueryStatistics`) |
| `src/tree.zig` | process-tree grouping and labelling (pure, tested) |
| `src/stats.zig` | rates, wake-ups, percentiles, leak slope (pure, tested) |
| `src/report.zig`, `src/history.zig` | the JSON exports (tested by parsing their output) |
| `src/gui.zig` | the window and the Settings window |
| `src/depth.zig` | one-mesh surfaces (raised, pressed-in, the header bar), keys, switches, segmented choices, meters |
| `src/palette.zig`, `src/themes_gen.zig` | palettes, contrast checks, depth levels (pure, tested); the generated OpenCode themes |
| `src/theme.zig` | the active palette as dvui colours and a dvui theme |
| `src/settings.zig` | `settings.json`: defaults, parsing, clamping, saving (tested) |
| `tools/gen-themes.mjs` | writes `src/themes_gen.zig` from OpenCode's theme files |
| `src/cli.zig`, `src/threads.zig` | the command line |
| `src/sys.zig` | the small `std.Io` and Win32 writers |

## License

MIT, see [LICENSE](LICENSE). The exe embeds MIT, public-domain and
font-licensed code, and theme colours from OpenCode (MIT); see
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
