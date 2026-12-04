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

## Step 2: where layout goes

### Zones

`client:prof` (src/client/prof/prof.odin) is a small hierarchical timer for
the UI thread. `prof.zone("name")` times the rest of the scope, and
`prof.begin`/`prof.end` time a stretch that isn't a scope of its own. Each
zone keeps its call count, its total (inclusive) time, and its self time,
which is the total less the zones inside it.

Zones are only compiled in with `-define:YAP_PROF=true`
(`build.bat -o:size -define:YAP_PROF=true`); otherwise they are empty procs
and cost nothing, and `-profile`/`-bench` report the phases only. Compiled in,
a zone costs a check of a thread-local bool while profiling is off. With
`-profile` or during `-bench`, the summary lists every zone per frame:

```
zone                          calls   total ms    self ms  (per frame)
```

Zones are on the top-level areas (rail, header, channel list, side panel,
members, floating windows, menus), on the timeline's two loops (all
heights, laid-out messages), on the per-message procs (`timeline_message`,
`chat_message`, `rich_text`, `message_height`), and on text measuring
(`ui_text_width`, `font_text_width`, `needs_shaping`, `shaped_text`,
`markdown_parse`).

Zones add ~0.5 ms to a frame while they are measuring, nearly all of it in
the ~2300 text-measuring calls, so those zones overstate their own share.
Compare phase times (layout, frame) only between builds without them.

### Breakdown (Static, same setup as the baseline, zones on)

| zone                      | calls/frame | total ms | self ms |
|---------------------------|------------:|---------:|--------:|
| layout                    | 1           | 2.24     |         |
| **members_panel**         | 1           | **1.38** |         |
| - **members.sort**        | 1           | **1.24** | 1.24    |
| - members.rows            | 1           | 0.13     | 0.05    |
| - members.build           | 1           | 0.01     | 0.01    |
| side_panel / timeline     | 1           | 0.84     |         |
| - timeline.laid_out       | 1           | 0.68     |         |
| -- timeline_message       | 26          | 0.67     | 0.08    |
| --- rich_text             | 28          | 0.54     | 0.10    |
| ---- ui_text_width        | 2293        | 0.63     | 0.17    |
| ----- font_text_width     | 2293        | 0.46     | 0.35    |
| ----- needs_shaping       | 2486        | 0.11     | 0.11    |
| - timeline.all_heights    | 1           | 0.16     |         |
| -- message_height         | 50          | 0.16     | 0.07    |
| everything else           |             | < 0.03 each |      |

Scroll is the same, except that more messages are laid out (36), so the
timeline is 1.25 ms and text measuring is ~3250 calls.

### What this says

1. **Sorting the member list is ~55% of layout.** `members_list`
   (ui_profiles.odin) builds and sorts every member each frame, and its
   comparator calls `strings.to_lower` on both names for *every comparison*
   (O(n log n) allocations). Lowercasing each name once before sorting, or
   keeping the sorted list until the members, their presence or roles
   change, should take ~1.2 ms of the ~2.0 ms layout away.
2. **The timeline's cost is text measuring.** ~2300 `ui_text_width` calls
   per frame for ~26 laid-out messages: rich text is measured piece by piece
   (word by word while wrapping) every frame. Each piece is cheap (~0.2 µs),
   but they add up to ~0.5 ms. Caching the wrapped and measured lines per
   message (the timeline already caches layouts by message id in
   `st.layouts`, which keeps `message_height` cheap) would remove most of
   it while drawing too.
3. Heights for all loaded messages (`timeline.all_heights`, 50) are only
   ~0.16 ms thanks to that cache, and the rest of the UI is noise.

With 1 and 2 done, layout would be ~0.3-0.5 ms. Render (~0.1 ms CPU) and
present then become a real share of the frame, which is where batching and
partial redraws come back in.

## Step 3: the member list's sort

`members_list` now lowercases each name once, into the `Member` it sorts,
instead of in every comparison. The order is the same (same keys, same tie
break on the account id).

With zones (`YAP_PROF=true`), Static:

| zone          | before   | after    |
|---------------|---------:|---------:|
| members.sort  | 1.24     | 0.04     |
| members.build | 0.01     | 0.05     |
| members_panel | 1.38     | 0.22     |

Without zones, against the baseline (mean ms, release build):

| phase  | Static before | Static after | Scroll before | Scroll after |
|--------|--------------:|-------------:|--------------:|-------------:|
| layout | 2.04          | **0.68**     | 2.16          | **0.86**     |
| frame  | 2.34          | **1.00**     | 2.47          | **1.16**     |
| frames/s (bench) | 423 | 979          | 401           | 842          |

Layout is now ~70% of a frame. The timeline's text measuring (item 2 above)
is most of what is left of it. Present (~0.17 ms), render (~0.1 ms) and the
GPU (~0.1 ms) are now about a third of the frame.

## Step 4: cache each message's wrapped lines

### What happens now

For every message laid out in a frame (on screen plus a screen either side,
~25-40), `timeline_message` -> `chat_message` -> `rich_text` builds the
message's `Rich` (`message_rich`: mentions, emoji, links, markdown) and calls
`rich_layout`, which wraps every line with `rich_wrap`. `rich_wrap` calls
`ctx.text_width` **once per character**, so a message's wrapping costs as
many measurements as it has characters. That is most of the ~2300
`ui_text_width` calls a frame. `rich_pieces` then measures each piece of
each line again to draw it (a few calls per line).

`message_height` already caches each message's height in `Msg_Layout`
(`UI_Timeline.layouts`), with the conditions under which it is still right,
so heights cost little. Only the drawing wraps afresh every frame.

### The change

Keep `rich_layout`'s result, the `[]Rich_Line` of each piece of a message's
text, and use it again while what it depends on is unchanged.

1. **Where.** A map in `UI_Timeline` beside `layouts`:
   `wrapped: map[i64]Wrapped`, keyed by the piece's select item
   (`msg_id * ITEMS_PER_MESSAGE + piece`). The item already names a message's
   header, its text and each piece of text between its pictures, uniquely in
   a timeline. Each thread window has its own `UI_Timeline` and so its own
   cache.

   ```odin
   Wrapped :: struct {
   	key:   Wrap_Key,
   	lines: [dynamic]Rich_Line, // context.allocator, so memtrack counts it
   }
   Wrap_Key :: struct {
   	width:      i32,
   	text:       u64, // hash of what is wrapped (below)
   	generation: int, // render.measure_generation
   }
   ```

2. **The key: everything the wrapping depends on.**
   - `width`: the layout width the text is wrapped at.
   - `text`: an FNV-64 hash of the `Rich`'s shown text, its runs (markdown
     styles), its line kinds/quotes/markers, and its atoms (mention, emoji and
     link spans). Hashing is one pass over the bytes, far cheaper than
     measuring each character, and it catches edits, mention names that
     change, emoji that resolve, and a different markdown result without
     having to list their causes.
   - `generation`: a new `render.measure_generation(r)` that changes whenever
     text would measure differently: the chat's zoom (`set_chat_zoom`), the
     display scale (`render` sees a new `scale`), the system fonts or system
     emoji being switched (`set_system_fonts`, `set_system_emoji`;
     generalizing `system_fonts_generation`). Measurements are in logical
     pixels but rounded per glyph at the physical scale, so the scale counts.

3. **The API.** `rich_layout`, `rich_height` and `rich_text` take an
   optional `cache: ^Wrapped = nil`. With one, `rich_layout` returns the
   cached lines when the key matches, and otherwise wraps, copies the lines
   into the cache and stores the key. Without one (pins, search, previews, the
   composer, tests) nothing changes. `chat_message` and `chat_text_piece`
   pass it down; `timeline_message` and `message_height` look it up with
   `map_entry(&st.wrapped, item)`. `message_height` wrapping a message to
   work out its height fills the cache that the drawing then uses, as long as
   both wrap at the same width (they should: see "Checks").

4. **Freeing.** Wherever `layouts` loses entries, `wrapped` loses those
   messages' entries too, deleting their `lines`: the pruning in `timeline`
   (messages that left the window; by `item / ITEMS_PER_MESSAGE`),
   `timeline_reset` and `timeline_destroy`. Entries for a message whose
   pieces changed (an edit that adds a picture) are overwritten or pruned
   with the message.

5. **What stays as it is.** `rich_pieces` still measures each piece to draw
   it, the header (`selectable_header`) is still measured, and
   `message_rich` still parses each message every frame. Those are fewer,
   longer calls. If the bench still shows them, a second step can keep the
   pieces' widths in `Wrapped` too, and the parsed `Rich` per message.

### Memory

`Rich_Line` is 72 bytes. A message of one to three lines is ~100-250 bytes
with the allocation's header, for each message laid out at least once since
it entered the window. The window is 150 messages (three history pages)
when at the end, more while scrolled far back: ~20-40 KB usually, ~250 KB
for 1000 messages. Measured after the change with memtrack's report
(Settings > Memory > Write to log) after opening the busiest channel and
after scrolling back through several pages; the cache's allocations show
under ui_rich_text.odin / ui_timeline.odin.

### Checks

- **Tests** (ui_rich_text_test.odin): with a cache, `rich_layout` returns the
  same lines as without, on a first and a second call; a changed width, text
  (an edit, a mention's new name) or generation gives a fresh wrap; a table
  and a code block survive caching.
- **Hit rate**: a `prof` zone around the wrap on a miss
  (`rich_layout.miss`) beside `rich_layout`, so a `YAP_PROF=true` bench shows
  hits and misses per frame. In Static and Scroll there should be ~0 misses
  after the first frame. Many misses mean the height and the drawing wrap at
  different widths and evict each other (one entry per item); then make the
  widths agree, or keep an entry per (item, width).
- **Heights still agree with drawing**: a run with `TIMELINE_DEBUG` set,
  which logs any message drawn at another height than worked out.
- **By hand**, on the real server without sending anything: resize the
  window (rewraps), change the chat's text size and the UI scale, toggle
  system fonts, a channel with tables, code, quotes, long words, right-to-left
  text and emoji, a thread window, and scroll through history and back to the
  end.
- **Bench** (without zones), Static and Scroll against Step 3. Expected:
  `ui_text_width` calls per frame from ~2300 to a few hundred, and layout
  from ~0.7-0.85 ms to perhaps ~0.3-0.4 ms.

### Risks

- A dependency that the key misses would leave text wrapped as it was (wrong
  until the message changes or leaves the window). Hashing the whole `Rich`
  plus the generation is meant to make that hard; the tests and the manual
  list above are where it would show.
- Selection and hit testing use the drawn lines (`select_line`), so they come
  from the same cached lines and stay consistent with what is drawn.

### As built

As planned, with these details:

- `rich_layout`'s cache argument comes with the generation it is for
  (`rich_layout(ctx, r, width, cache, generation)`), since it only has the
  microui context. `rich_text` takes it from `ui.renderer`, and
  `message_height` passes it to `rich_height`.
- `render.measure_generation` is a counter that goes up in `set_chat_zoom`,
  `set_system_emoji` and `slot_prepare` when a font's scale changes (the
  display's scale or a zoom), plus the system fonts' own generation.
- The hash also takes the font the text is measured in
  (`ctx.style.font`).
- `wrapped` is pruned in the same pass as `layouts`.

### Another cost: `line_spans` on every line

With the cache, `ui_text_width` only went from ~2300 to ~1500 calls a frame
(zones on, Static), with no misses after the first frame. Zones on the
procs that `rich_text` calls showed where the rest went: `line_is_rtl`, which
`rich_text` calls for every line it draws, was ~0.59 ms of `rich_text`'s
~0.67 ms. For a message's text, `line_spans` measured each character of each
run (each prefix of the run, so quadratic in the run's length) to build the
characters' spans before it found that nothing in the line is shaped, and
then threw them away. Most lines have nothing shaped in them. It now checks
whether any of the line's runs is shaped first and returns at once if not.
For lines that are shaped, nothing changes.

### Results

Zones on (`YAP_PROF=true`), per frame, the same setup as the baseline:

| zone           | Static before | Static after | Scroll after |
|----------------|--------------:|-------------:|-------------:|
| ui_text_width  | ~2300 calls   | 555 calls    | 622 calls    |
| rich_text      | 0.54 ms       | 0.10 ms      | 0.13 ms      |
| rich_layout.miss | (no cache)  | 0            | 0            |

Without zones, against Step 3 (mean ms, release build):

| phase  | Static before | Static after | Scroll before | Scroll after |
|--------|--------------:|-------------:|--------------:|-------------:|
| layout | 0.68          | **0.50**     | 0.86          | **0.58**     |
| frame  | 1.00          | **0.85**     | 1.16          | **0.94**     |
| frames/s (bench) | 979 | 1145         | 842           | 1032         |

A `YAP_TIMELINE_DEBUG=true` run of Scroll logged no message drawn at
another height than worked out.

Layout is still ~60% of a frame. What is left of it is the member list
(~0.22 ms with zones on, most of it `members.rows` and `members.build`) and
the timeline's remaining measuring (`rich_pieces`, the headers, and
`message_rich` parsing each message every frame). Present (~0.2 ms), render
(~0.1 ms) and the GPU (~0.1 ms) are now about 45% of the frame.

Not done yet: the memory measurement (memtrack's report after the busiest
channel and after scrolling back several pages) and the checks by hand
(resizing, the chat's text size, the UI scale, system fonts, tables, code,
quotes, right-to-left text, thread windows).
