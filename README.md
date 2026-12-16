# exepert-vitals

A small Windows monitor that shows every metric of a running app's whole
process tree, written in [Zig](https://ziglang.org) with
[dvui](https://github.com/david-vanderson/dvui) on Direct3D 11. Built to
make [EXEPERT Desktop](https://exepert.com) light: point it at an app, watch
the tree, and export one JSON report to hand to an agent.

![exepert-vitals watching EXEPERT Desktop: 40 processes, WebView2 helpers folded](docs/media/window.png)

*Watching EXEPERT Desktop (Stable) on the author's PC: the app and its 39
WebView2 processes, 33 renderers folded into one row.*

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

## Install

Download `exepert-vitals-vX.Y.Z-windows-x86_64.zip` from
[Releases](https://github.com/exepert-ai/exepert-vitals/releases).

1. Check it against `SHA256SUMS`:

   ```powershell
   (Get-FileHash .\exepert-vitals-v0.1.2-windows-x86_64.zip -Algorithm SHA256).Hash
   ```

2. Unzip it anywhere and run `exepert-vitals.exe`.

It is one portable exe, with no installer and no settings file. The exe is
not code-signed yet, so SmartScreen may ask once. It runs on Windows 10 and 11, x64.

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

The monitor holds itself to these budgets. The figures below are for v0.1.2
(ReleaseSmall). They were measured on the author's PC:

- Windows 11 26H2, 32 logical processors, 128 GB RAM, GeForce RTX 3060;
- 614 processes and about 17,500 threads running;
- EXEPERT Desktop Stable running with 40 processes.

A second `exepert-vitals record --pid <monitor>` instance measured the
window over 2 minutes, after a 2-minute warm-up (WARP's memory settles only
after about a minute).

| Budget | Target | Measured |
|---|---|---|
| exe size | under 2 MB | **1,936,896 bytes** (1.85 MiB, baseline x86-64) |
| idle private memory, no target | under 15 MB | 19.3 MB commit, **13.5 MB** private working set (p50) |
| idle private memory, watching EXEPERT (40 processes), GPU statistics on | under 15 MB | 20.2 MB commit, 15.9 MB private working set (p50) |
| sampling | 1 Hz | every 0.99–1.00 s; a sample takes 15–20 ms here |
| wake-ups while minimised | 0 | **0/s** (p50, p95 and max over 60 s, 0% CPU) |
| redraw only on change | yes | one frame per sample, plus input and hover animations; none while minimised |

Task Manager's Memory column is the private working set: it is under 15 MB
with no target and just over it while watching EXEPERT. The commit is over
15 MB in steady state, so **the idle-memory budget is not met there**.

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
  sparkline is one triangle mesh.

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
| `src/gui.zig`, `src/theme.zig` | the window |
| `src/cli.zig`, `src/threads.zig` | the command line |
| `src/sys.zig` | the small `std.Io` and Win32 writers |

## License

MIT, see [LICENSE](LICENSE). The exe embeds MIT, public-domain and
font-licensed code; see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
