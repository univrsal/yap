# Rendering performance: measuring, batching and partial redraws

Branch `better-drawing`. The client draws with microui (immediate mode): a
frame lays out the whole UI, microui records a command list (rects, text,
icons, clip changes), and `render.render` (src/client/render/render.odin)
turns it into quads and hands them to the GPU backend (Direct3D 11 on
Windows, Metal on macOS, OpenGL elsewhere).

Frames are already only drawn when something changed (`frame_due` in
ui_frame.odin), so an idle client costs nothing. The cost is in the frames
that are drawn: scrolling, hovering, typing, animations (fades, the voice
meter, animated pictures), and every frame after a network event.

## How a frame is drawn today

`draw_frame` (ui_frame.odin):

1. **Prep**: images, fonts, theme, style.
2. **Layout**: `mu.begin` .. `layout` .. `mu.end`. Builds the whole UI,
   measuring text (shaping) as it goes, and writes the command list.
3. **Settle**: hashes the command list to see if another frame is needed.
4. **Render** (`render.render`): walks the commands in order, generating four
   vertices per quad into `Renderer.vertices`. The pending quads are
   **flushed** (one draw call) whenever
   - the texture changes (UI font atlas, a bold/italic face, fallback glyphs,
     emoji sheet, icon atlas, each picture, ...),
   - a clip command comes (a scissor change),
   - or 4096 quads are pending.
   Each flush on D3D11 is a `Map` + copy + `Unmap` of the vertex buffer, three
   pixel-stage state changes and a `DrawIndexed`.
5. **Present**: `Present` (waits for vsync).

So the renderer already batches *consecutive* quads that share a texture and
clip. What it doesn't do is reorder: text in the bold face between two
regular runs, an avatar between two names, or every clip change splits a
batch.

## The two ideas

### A. Fewer draw calls (batching)

Options, roughly from cheapest to most invasive:

1. **One vertex upload per frame.** Generate all vertices first, record draw
   ranges (texture, kind, scissor, first, count), upload once, then issue the
   draws. Removes a Map/Unmap per draw call; no visual change.
2. **Clip in the shader instead of a scissor.** Pass the clip rect per vertex
   (or per draw range in a small buffer) and discard/clamp in the pixel
   shader, or clip quads on the CPU (they are axis-aligned rects, so clipping
   is just clamping positions and UVs). Clip changes then never flush.
3. **Fewer textures.** Put the faces of a font (Regular/Bold/Italic/...), the
   fallback glyphs and the icons into one atlas, or use a texture array /
   several bound textures with a texture index per vertex. Text in mixed
   faces and icons next to text then stay in one batch.
4. **Reordering within a layer.** Within a root container, quads that don't
   overlap could be sorted by texture. Needs overlap tests to keep the
   painter's order correct; only worth it if 1-3 leave many draws.

### B. Only redraw what changed (partial redraws)

As in <https://blickeditor.com/blog/caching-an-immediate-mode-ui>: compare
this frame's commands with the last frame's per region and redraw only the
regions that differ.

- Split the screen into tiles (or use the root containers / clip rects as
  regions), hash the commands that touch each one, and only re-render the
  tiles whose hash changed, with a scissor, into a persistent back buffer.
- Needs a swap chain whose contents survive a present (D3D11:
  `FLIP_SEQUENTIAL` keeps the back buffer only with care; simplest is to
  render into our own texture and copy/blit it to the back buffer), and
  `Present1` with dirty rects lets the compositor do less too.
- Saves GPU (fill) and the CPU cost of vertex generation and submission. It
  does **not** save layout, which still runs for the whole UI every frame to
  produce the commands. If layout turns out to dominate, partial redraws
  alone won't help much; caching laid-out text (shaping, wrapping) would be
  the bigger win.

`settle` already hashes the whole command list per frame, so the hashing is
a known, cheap cost.

## Step 1: measure (this change)

Before changing anything we need numbers, and a way to get the same numbers
again after each change.

### What is measured

Per drawn frame, CPU time of each phase (`time.tick_now` around each):

| phase    | what it covers                                                     |
|----------|--------------------------------------------------------------------|
| prep     | everything in `draw_frame` before `mu.begin`                       |
| layout   | `mu.begin` .. `mu.end` (building the UI, measuring/shaping text)   |
| post     | settle hash, cursor, after-frame hooks                             |
| render   | `render.render`: command walk, vertex generation, atlas uploads, submission |
| submit   | the part of render spent inside `gpu_draw` (upload + draw call)    |
| present  | `gpu_present` (includes waiting for vsync unless it is off)        |
| frame    | the whole `draw_frame`                                             |
| gpu      | GPU time of the frame from timestamp queries (D3D11 only for now)  |

And counters per frame: microui commands by kind (text, rect, icon, clip),
command list bytes, quads, draw calls, and why each batch was flushed
(texture change, clip, full buffer, end of frame), texture binds, glyph
atlas uploads.

### How

- `-profile`: collects the stats and logs a summary (mean, p50, p95, max per
  phase, mean of each counter) every 2 seconds of drawn frames. Use it while
  using the client normally to see what real interactions cost.
- `-bench:<seconds>`: a repeatable run. Waits `-bench-warmup` seconds (default
  8, to connect and load the timeline), then redraws continuously with vsync
  off for the given time, writes the summary to the log and to
  `-bench-out:<file>` (JSON, for comparing runs), and quits.
  `-bench-scenario` picks what changes between frames:
  - `static`: nothing; the same frame over and over. The floor for a frame.
    (Partial redraws would make this nearly free.)
  - `scroll`: scrolls the timeline up and down a little each frame. The
    common heavy case: everything in the chat moves.
  - `hover`: moves the pointer across the window, so hover states change in
    small areas. The case partial redraws are for.

Run with the real server's data (local config), without sending anything.
Note the window size, since everything scales with it; the bench uses
whatever size the window opens at, which the settings remember.

### Beyond the built-in numbers

Odin builds a PDB, so a sampling profiler (Superluminal, VTune, Windows
Performance Analyzer / `wpr`, or Visual Studio's) on `bin\yap.exe` under
`-bench` shows where inside layout and render the time goes. If layout turns
out to matter, a spall trace (`core:prof/spall`) around the main layout
procs is the next step.

## Baseline

2026-12-04, `better-drawing` at d522d62 + this instrumentation, Windows 10,
Direct3D 11, built like a release (`build.bat -o:size`), the real server's
data (channel with pictures), window 1334x1048 at scale 1.00.
`bin\yap.exe -bench:10 -bench-warmup:10 -bench-scenario:<X> -bench-out:<file>`.

Mean ms per frame (p95 in brackets):

| phase   | Static        | Scroll        | Hover         |
|---------|---------------|---------------|---------------|
| frame   | 2.34 (2.46)   | 2.47 (2.66)   | 2.22 (2.41)   |
| prep    | 0.007         | 0.007         | 0.008         |
| layout  | **2.04** (2.15) | **2.16** (2.34) | **1.92** (2.07) |
| post    | 0.03          | 0.03          | 0.03          |
| render  | 0.09          | 0.09          | 0.09          |
| submit  | 0.03          | 0.03          | 0.03          |
| present | 0.17          | 0.18          | 0.17          |
| gpu     | 0.10          | 0.10          | 0.09          |

Per frame: ~80-90 text, ~15 rect, ~145 icon and ~8 clip commands (14 KB);
~1200 quads in **~175 draw calls**, of which ~165 are texture switches and
~8 clip changes.

An unoptimized build (plain `build.bat`) is ~3x slower in layout
(6.2 ms) and ~2x in render, so always compare like with like.

### What this says

- **Layout is ~87% of a frame.** Render (all of vertex generation and
  submission) is ~4%, and the GPU itself needs ~0.1 ms.
- Batching would cut the draw calls from ~175 to perhaps 10-20, but they only
  cost ~0.03 ms of submission and a share of ~0.1 ms of GPU time today. It
  can save at most ~0.1-0.15 ms of a 2.3 ms frame.
- Partial redraws as in the article skip rendering unchanged regions, but
  layout still runs for the whole UI to produce the commands that are
  compared. They also save at most the ~0.3 ms of render + present + GPU.
- So neither A nor B moves the number that matters on this machine. They may
  matter more on a weak or integrated GPU, at a high resolution (fill), or on
  the OpenGL/Metal backends, which aren't measured yet.

## Step 2: find out where layout goes

Before choosing an optimization, break layout down:

1. A sampling profiler on `bin\yap.exe -bench:30 -bench-scenario:Scroll`
   (the PDB is there): which procs dominate inside `layout`. Suspects: text
   measurement and shaping (`font_text_width`, `shaped_text`) called for every
   message every frame, wrapping/markdown parsing of messages
   (`ui_rich_text.odin`, `richtext`), and avatar/picture lookups.
2. Spall zones (`core:prof/spall`) around the big layout procs (sidebar,
   timeline, composer, member list) to attribute time per area of the screen,
   behind `-profile`.

Likely directions after that: caching laid-out messages (wrapped lines,
shaped runs) keyed by text + width + zoom, and skipping layout of messages
that are scrolled out of view. Those cut layout itself. Partial redraws and
batching stay on the list for later, measured with the same benches.
