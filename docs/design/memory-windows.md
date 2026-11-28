# Client memory on Windows: measurements and what to save

Follow-up to [memory.md](memory.md), which measured Linux and listed Windows
as not covered. Measured 2026-11-28 on master (b900c50), a `-debug` build on
Windows 10 with an AMD GPU (D3D11), connected, a few picture channels
scrolled. Each finding below is a step to implement and check on its own.

## How it was measured

- The client's own report (Settings > Memory > Write to log): resident
  134 MB (peak 239), **private 209 MB**, **45 MB counted**, 48 MB of GPU
  textures (roughly), 128 MB temp allocator peak.
- VMMap (Sysinternals) on the running client, exported to CSV. Private
  memory by type: Heap 106 MB, Private Data 99 MB, Image 7 MB, stacks 1 MB.
- Visual Studio native heap snapshots (Debug > Attach, or `devenv
  /debugexe bin\yap.exe`, F11 to stop on the first line, enable Heap
  Profiling in Diagnostic Tools, F5). Needs `build.bat -debug` for the PDB.
  Only allocations made after profiling was switched on are in it, so start it
  before anything runs. Copy the tree out with Ctrl+C after expanding the
  branches (Numpad `*` expands one node's children).

## Where the 164 MB the tracker doesn't count is

The tracker counts what goes through Odin's allocators, 45 MB. The rest:

| Where | Size | Seen by the report |
| --- | --- | --- |
| Graphics driver, user-mode heap (device, swapchain, pipelines: `gpu_init` 23.6 MB; the emoji sheet's copy 8.4 MB; other textures 1.2 MB) | ~33 MB of heap | no |
| Graphics driver, `Read/Write/WriteCombine` private data (four regions of 32.7, 29.1, 15.6 and 11.0 MB) | 98 MB of commit | no (textures are "roughly") |
| `core:os` scratch arenas, 3 x 4 MB (main thread, two on the net thread) | 12.6 MB of commit, almost none resident | no |
| Decoded emoji sheet kept in a decode worker's temp arena (finding 1) | 8.8 MB | as "temp allocator" |
| Notification sounds decoded to PCM, voice rings | 7.3 MB | yes |
| Animated WebP decoders (libwebp's `calloc`) | 4-5 MB, grows with animations | no |
| Glyph atlases, layout, disk poll and the rest | ~27 MB | mostly |

**Why Task Manager showed 8 MB after VMMap's "Empty Working Set":** its
Memory column is the private *working set* (pages in RAM). Trimming moves
pages out until they are touched again; the commit (private bytes) doesn't
change. Most of the process is cold: the driver's write-combined regions
(one had 68 KB of 29 MB resident) and the untouched scratch arenas. Use
private bytes or the report's "private" line, not Task Manager's default
column, when comparing.

## Findings, in the order to do them

### 1. Decoded QOI (the emoji sheet) is kept forever by the decode worker (8.8 MB)

`clipboard.decode_qoi` (`clipboard/clipboard_decode.odin`) decodes with
`context.temp_allocator`, then copies the pixels to the caller's allocator.
The temp allocator is an arena that only `free_all` empties: the UI thread
does it every frame and the net thread in `conn/client.odin`, but the decode
worker (`ui_images_worker_native.odin`) never does. The sheet is the first big
thing it decodes, so its temp arena grows a block of 8.79 MB that stays (the
arena also keeps its first block after `free_all`, see `memtrack.thread_init`).
Two snapshots a minute apart both had `decode_qoi` at 8,791,246 bytes live.

**Proposal**: decode with the `allocator` that was passed and hand the pixel
buffer over, with no second copy (take the buffer from `q.pixels`, release the
`Image` struct around it). Also `free_all(context.temp_allocator)` after each
job in the worker, so nothing else it does with temp memory piles up there.
Check: `imaging/image_test.odin` (it calls `clipboard.decode`), and the
report's temp allocator line, which should drop by about 8.8 MB.

### 2. `core:os` scratch arenas: 4 MB each, three of them (12.6 MB of commit)

`os.get_env_alloc` (main thread, `platform.default_config_path`),
`conn.with_default_port` and `common.load_or_create_private_key` (net
thread) each make core:os's per-thread scratch arena, one 4 MB block. It is
committed but hardly touched: it is why VMMap shows heap segments of 4.1 MB
with a few KB resident. It is the "finding 5" of memory.md, measured here.

**Proposal**: avoid the first lookup on those threads or pass an allocator that
isn't the scratch arena (the temp allocator, a small buffer), or free the
arena after start. Check private memory (not resident) in the report.

### 3. Notification sounds are kept decoded (6.2 MB)

`client.sounds_session_init > audio.notifications_set > sound_acquire >
sound_decode > decode_ogg_opus` decodes every notification sound to PCM at
session start (`audio/sound_store.odin`, 6.9 MB live in the report).

**Proposal** (smallest first): keep the PCM as 16-bit if it is float now; keep
the Opus data and decode when a sound plays; decode only the sounds that are
on. To check what the format is before choosing.

### 4. Animated WebP decoders (4-5 MB and growing)

`decode_job > anim_start > webp.anim_open > WebPAnimDecoderNewInternal`:
~700 allocations, 4.2 MB in the second snapshot and 1.05 MB in the first, by
libwebp's own `calloc` (a canvas per decoder), so the report doesn't count
it, plus 1.1 MB for the current frame.

**Proposal**: check how long a decoder lives after its picture leaves the
screen (`ui_images_anim_native.odin`), and cap the number of live ones.

### 5. The graphics driver (~33 MB heap, 98 MB commit): measure it first

This is the biggest share and mostly a fixed cost of D3D11 on this driver
(`render/gpu_d3d11.odin`: a hardware device, a blit-model swapchain with
`BufferCount = 1`), but the report only shows "GPU textures (roughly)".

**Proposal**: (a) add the swapchain's size and format and the dynamic and
staging buffers to the Memory report (`client/ui_memory.odin`), and a Windows
section with `GetProcessMemoryInfo`'s private usage, so the report accounts for
the 98 MB; (b) the emoji sheet's 8.4 MB driver copy next to the 16.8 MB (or
whatever it is) texture: a smaller sheet or a compressed format, as memory.md
already says; (c) check the other `CreateDevice` flags for anything that adds
memory. Nothing was found in a grep of `gpu_d3d11.odin`, but the whole device
creation wasn't read.

## Not covered

A release build (a `-debug` build pads and doesn't inline, so some numbers
here are higher), Intel and NVIDIA drivers, and a WPR/WPA trace for the
driver's frames (VS shows them as external frames only).
