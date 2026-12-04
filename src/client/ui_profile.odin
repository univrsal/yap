package client

import "client:prof"
import "client:render"
import log "common:wlog"
import "core:fmt"
import "core:math"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"
import mu "vendor:microui"

// Profiling the drawing of frames (docs/design/render-perf.md).
//
// With -profile, every drawn frame's phases are timed and the renderer's
// counters kept, and a summary is logged every PROFILE_REPORT of frames.
//
// With -bench:<seconds>, the client waits for -bench-warmup seconds (to
// connect and load the timeline), then draws frames back to back with vsync
// off for that long, changing what -bench-scenario says between them, logs the
// summary, writes it to -bench-out as JSON if given, and quits.

Bench_Scenario :: enum {
	Static, // the same frame again and again
	Scroll, // the timeline scrolls up and down
	Hover, // the pointer moves across the window
}

Profile_Options :: struct {
	on:       bool,
	bench:    f64, // seconds to measure for; 0 for no bench
	warmup:   f64, // seconds before the bench starts
	scenario: Bench_Scenario,
	out:      string, // where the bench's summary goes (JSON), or ""
}

// One drawn frame.
@(private = "file")
Frame_Sample :: struct {
	prep, layout, post, draw, submit, present, frame: time.Duration,
	stats:                                             render.Frame_Stats,
}

Profile :: struct {
	opts:        Profile_Options,
	samples:     [dynamic]Frame_Sample,
	gpu:         [dynamic]time.Duration, // GPU times as they come back
	since:       time.Tick, // when the samples started
	started:     time.Tick, // when the client started (for the warmup)
	measuring:   bool, // the bench is running
	frame:       int, // frames since the bench started, for the scenarios
	// The layout's zones (client:prof) summed over the samples, by the
	// zone's index.
	zones:       [prof.MAX_ZONES]prof.Zone_Stat,
	zone_count:  int,
}

// Profile_Times are the ticks between the phases of draw_frame.
Profile_Times :: struct {
	start, layout, post, render, present, end: time.Tick,
}

// How often -profile logs a summary.
@(private = "file")
PROFILE_REPORT :: 2 * time.Second

profile_init :: proc(ui: ^UI, opts: Profile_Options) {
	p := &ui.profile
	p.opts = opts
	p.opts.on ||= opts.bench > 0
	p.started = time.tick_now()
	p.since = p.started
	if p.opts.on && opts.bench == 0 {
		render.gpu_timing(&ui.renderer.gpu, true)
		prof.enable(true)
		log.info("profile: timing frames, summary every 2 s")
	}
	if opts.bench > 0 {
		log.infof(
			"profile: bench %v for %.0f s after %.0f s of warmup",
			opts.scenario,
			opts.bench,
			opts.warmup,
		)
	}
	if p.opts.on && !prof.ENABLED {
		log.info("profile: layout zones not compiled in; build with -define:YAP_PROF=true for them")
	}
}

profile_destroy :: proc(ui: ^UI) {
	delete(ui.profile.samples)
	delete(ui.profile.gpu)
}

// profile_continuous says whether the loop should draw frames back to back,
// without waiting for events.
profile_continuous :: proc(ui: ^UI) -> bool {
	return ui.profile.measuring
}

// profile_tick runs once per turn of the loop: it starts and ends the bench,
// and asks for a frame while it runs.
profile_tick :: proc(ui: ^UI) {
	p := &ui.profile
	if p.opts.bench <= 0 {
		return
	}
	now := time.tick_now()
	if !p.measuring {
		if time.duration_seconds(time.tick_diff(p.started, now)) < p.opts.warmup {
			return
		}
		p.measuring = true
		p.frame = 0
		p.since = now
		profile_clear(p)
		prof.enable(true)
		_ = prof.take()
		// Throughput, not the display's rate.
		render.gpu_swap_interval(&ui.renderer.gpu, 0)
		render.gpu_timing(&ui.renderer.gpu, true)
		log.infof("profile: bench started (%v)", p.opts.scenario)
	}
	if time.duration_seconds(time.tick_diff(p.since, now)) >= p.opts.bench {
		profile_bench_done(ui)
		return
	}
	ui_redraw(ui)
}

// profile_inject feeds the bench scenario's input for the next frame. Call it
// before mu.begin.
profile_inject :: proc(ui: ^UI) {
	p := &ui.profile
	if !p.measuring {
		return
	}
	w, h := ui.metrics.logical_w, ui.metrics.logical_h
	switch p.opts.scenario {
	case .Static:
	case .Scroll:
		// Over the middle of the timeline, 30 frames up and 30 back down.
		mu.input_mouse_move(&ui.ctx, i32(w * 0.6), i32(h * 0.5))
		STEP :: 40
		mu.input_scroll(&ui.ctx, 0, -STEP if (p.frame / 30) % 2 == 0 else STEP)
	case .Hover:
		// Sweep across the window in rows, a few pixels a frame.
		STEP :: 7
		cols := max(int(w) / STEP, 1)
		rows := max(int(h) / 40, 1)
		x := (p.frame % cols) * STEP
		y := ((p.frame / cols) % rows) * 40 + 20
		mu.input_mouse_move(&ui.ctx, i32(x), i32(y))
	}
	p.frame += 1
}

// profile_frame records a frame drawn by draw_frame.
profile_frame :: proc(ui: ^UI, t: Profile_Times) {
	p := &ui.profile
	if !p.opts.on || (p.opts.bench > 0 && !p.measuring) {
		return
	}
	stats := ui.renderer.stats
	render_time := time.tick_diff(t.render, t.present)
	append(
		&p.samples,
		Frame_Sample {
			prep = time.tick_diff(t.start, t.layout),
			layout = time.tick_diff(t.layout, t.post),
			post = time.tick_diff(t.post, t.render),
			draw = render_time,
			submit = stats.submit,
			present = time.tick_diff(t.present, t.end),
			frame = time.tick_diff(t.start, t.end),
			stats = stats,
		},
	)
	if d, ok := render.gpu_frame_time(&ui.renderer.gpu); ok {
		append(&p.gpu, d)
	}
	zones := prof.take()
	p.zone_count = len(zones)
	for z, i in zones {
		sum := &p.zones[i]
		sum.name = z.name
		sum.calls += z.calls
		sum.total += z.total
		sum.self += z.self
	}
	if p.opts.bench == 0 && time.tick_since(p.since) >= PROFILE_REPORT {
		log.info(profile_summary(ui, context.temp_allocator))
		profile_clear(p)
		p.since = time.tick_now()
	}
}

@(private = "file")
profile_bench_done :: proc(ui: ^UI) {
	p := &ui.profile
	p.measuring = false
	prof.enable(false)
	log.info(profile_summary(ui, context.temp_allocator))
	if p.opts.out != "" {
		json := profile_json(ui, context.temp_allocator)
		if err := os.write_entire_file(p.opts.out, transmute([]u8)json); err != nil {
			log.errorf("profile: could not write %s: %v", p.opts.out, err)
		} else {
			log.infof("profile: wrote %s", p.opts.out)
		}
	}
	ui.quitting = true
}

@(private = "file")
profile_clear :: proc(p: ^Profile) {
	clear(&p.samples)
	clear(&p.gpu)
	p.zones = {}
	p.zone_count = 0
}

// The zones by their time, the most first, with their means per frame.
@(private = "file")
Zone_Mean :: struct {
	name:               string,
	calls, total, self: f64, // per frame; ms
}

@(private = "file")
zone_means :: proc(p: ^Profile) -> []Zone_Mean {
	out := make([]Zone_Mean, p.zone_count, context.temp_allocator)
	N := f64(max(len(p.samples), 1))
	for z, i in p.zones[:p.zone_count] {
		out[i] = {
			name  = z.name,
			calls = f64(z.calls) / N,
			total = time.duration_milliseconds(z.total) / N,
			self  = time.duration_milliseconds(z.self) / N,
		}
	}
	slice.sort_by(out, proc(a, b: Zone_Mean) -> bool {return a.total > b.total})
	return out
}

// Mean, median, 95th percentile and maximum of some durations, in ms.
@(private = "file")
Spread :: struct {
	mean, p50, p95, max: f64,
}

@(private = "file")
spread :: proc(ds: []time.Duration) -> Spread {
	if len(ds) == 0 {
		return {}
	}
	sorted := slice.clone(ds, context.temp_allocator)
	slice.sort(sorted)
	total: time.Duration
	for d in sorted {
		total += d
	}
	ms :: proc(d: time.Duration) -> f64 {return time.duration_milliseconds(d)}
	at :: proc(s: []time.Duration, q: f64) -> time.Duration {
		return s[min(int(math.floor(q * f64(len(s)))), len(s) - 1)]
	}
	return {
		mean = ms(total) / f64(len(sorted)),
		p50 = ms(at(sorted, 0.5)),
		p95 = ms(at(sorted, 0.95)),
		max = ms(sorted[len(sorted) - 1]),
	}
}

@(private = "file")
Phase :: enum {
	Frame,
	Prep,
	Layout,
	Post,
	Render,
	Submit,
	Present,
	Gpu,
}

@(private = "file")
PHASE_NAMES := [Phase]string {
	.Frame   = "frame",
	.Prep    = "prep",
	.Layout  = "layout",
	.Post    = "post",
	.Render  = "render",
	.Submit  = "submit",
	.Present = "present",
	.Gpu     = "gpu",
}

// The counters' means over the samples.
@(private = "file")
Counter_Means :: struct {
	cmd_text, cmd_rect, cmd_icon, cmd_clip, cmd_bytes: f64,
	quads, draws, atlas_uploads:                      f64,
	flushes:                                          [render.Flush_Reason]f64,
}

@(private = "file")
Summary :: struct {
	frames:  int,
	seconds: f64,
	phases:  [Phase]Spread,
	counts:  Counter_Means,
}

@(private = "file")
summarize :: proc(ui: ^UI) -> (s: Summary) {
	p := &ui.profile
	n := len(p.samples)
	s.frames = n
	s.seconds = time.duration_seconds(time.tick_since(p.since))
	if n == 0 {
		return
	}
	per := make([]time.Duration, n, context.temp_allocator)
	for phase in Phase {
		if phase == .Gpu {
			s.phases[phase] = spread(p.gpu[:])
			continue
		}
		for f, i in p.samples {
			switch phase {
			case .Frame:
				per[i] = f.frame
			case .Prep:
				per[i] = f.prep
			case .Layout:
				per[i] = f.layout
			case .Post:
				per[i] = f.post
			case .Render:
				per[i] = f.draw
			case .Submit:
				per[i] = f.submit
			case .Present:
				per[i] = f.present
			case .Gpu:
			}
		}
		s.phases[phase] = spread(per)
	}
	c := &s.counts
	for f in p.samples {
		st := f.stats
		c.cmd_text += f64(st.cmd_text)
		c.cmd_rect += f64(st.cmd_rect)
		c.cmd_icon += f64(st.cmd_icon)
		c.cmd_clip += f64(st.cmd_clip)
		c.cmd_bytes += f64(st.cmd_bytes)
		c.quads += f64(st.quads)
		c.draws += f64(st.draws)
		c.atlas_uploads += f64(st.atlas_uploads)
		for why in render.Flush_Reason {
			c.flushes[why] += f64(st.flushes[why])
		}
	}
	N := f64(n)
	c.cmd_text /= N
	c.cmd_rect /= N
	c.cmd_icon /= N
	c.cmd_clip /= N
	c.cmd_bytes /= N
	c.quads /= N
	c.draws /= N
	c.atlas_uploads /= N
	for &v in c.flushes {
		v /= N
	}
	return
}

// profile_summary is a few lines for the log.
@(private = "file")
profile_summary :: proc(ui: ^UI, allocator := context.allocator) -> string {
	s := summarize(ui)
	m := ui.metrics
	b := strings.builder_make(allocator)
	fmt.sbprintf(
		&b,
		"profile: %d frames in %.1f s (%.0f/s), %dx%d px at scale %.2f\n",
		s.frames,
		s.seconds,
		f64(s.frames) / max(s.seconds, 0.001),
		m.fb_w,
		m.fb_h,
		m.scale,
	)
	fmt.sbprintf(&b, "  %-8s %8s %8s %8s %8s  (ms)\n", "phase", "mean", "p50", "p95", "max")
	for phase in Phase {
		sp := s.phases[phase]
		fmt.sbprintf(
			&b,
			"  %-8s %8.3f %8.3f %8.3f %8.3f\n",
			PHASE_NAMES[phase],
			sp.mean,
			sp.p50,
			sp.p95,
			sp.max,
		)
	}
	c := s.counts
	fmt.sbprintf(
		&b,
		"  commands: %.0f text, %.0f rect, %.0f icon, %.0f clip (%.0f KB)\n",
		c.cmd_text,
		c.cmd_rect,
		c.cmd_icon,
		c.cmd_clip,
		c.cmd_bytes / 1024,
	)
	fmt.sbprintf(
		&b,
		"  quads: %.0f, draws: %.1f (texture %.1f, clip %.1f, full %.1f, end %.1f), atlas uploads: %.2f",
		c.quads,
		c.draws,
		c.flushes[.Texture],
		c.flushes[.Clip],
		c.flushes[.Full],
		c.flushes[.End],
		c.atlas_uploads,
	)
	if zs := zone_means(&ui.profile); len(zs) > 0 {
		fmt.sbprintf(
			&b,
			"\n  %-24s %10s %10s %10s  (per frame)",
			"zone",
			"calls",
			"total ms",
			"self ms",
		)
		for z in zs {
			if z.calls == 0 {
				continue
			}
			fmt.sbprintf(&b, "\n  %-24s %10.1f %10.3f %10.3f", z.name, z.calls, z.total, z.self)
		}
	}
	return strings.to_string(b)
}

// profile_json is the bench's summary for comparing runs.
@(private = "file")
profile_json :: proc(ui: ^UI, allocator := context.allocator) -> string {
	s := summarize(ui)
	m := ui.metrics
	b := strings.builder_make(allocator)
	fmt.sbprintf(&b, "{\n")
	fmt.sbprintf(&b, "  \"scenario\": \"%v\",\n", ui.profile.opts.scenario)
	fmt.sbprintf(&b, "  \"frames\": %d,\n  \"seconds\": %.3f,\n", s.frames, s.seconds)
	fmt.sbprintf(
		&b,
		"  \"framebuffer\": [%d, %d],\n  \"scale\": %.3f,\n",
		m.fb_w,
		m.fb_h,
		m.scale,
	)
	fmt.sbprintf(&b, "  \"ms\": {\n")
	for phase, i in Phase {
		sp := s.phases[phase]
		fmt.sbprintf(
			&b,
			"    \"%s\": {\"mean\": %.4f, \"p50\": %.4f, \"p95\": %.4f, \"max\": %.4f}%s\n",
			PHASE_NAMES[phase],
			sp.mean,
			sp.p50,
			sp.p95,
			sp.max,
			"," if int(i) < len(Phase) - 1 else "",
		)
	}
	fmt.sbprintf(&b, "  },\n")
	c := s.counts
	fmt.sbprintf(
		&b,
		"  \"per_frame\": {\"text\": %.1f, \"rect\": %.1f, \"icon\": %.1f, \"clip\": %.1f, \"command_bytes\": %.0f, \"quads\": %.1f, \"draws\": %.2f, \"flush_texture\": %.2f, \"flush_clip\": %.2f, \"flush_full\": %.2f, \"flush_end\": %.2f, \"atlas_uploads\": %.3f}\n",
		c.cmd_text,
		c.cmd_rect,
		c.cmd_icon,
		c.cmd_clip,
		c.cmd_bytes,
		c.quads,
		c.draws,
		c.flushes[.Texture],
		c.flushes[.Clip],
		c.flushes[.Full],
		c.flushes[.End],
		c.atlas_uploads,
	)
	fmt.sbprintf(&b, "  ,\"zones\": [")
	first := true
	for z in zone_means(&ui.profile) {
		if z.calls == 0 {
			continue
		}
		fmt.sbprintf(
			&b,
			"%s\n    {\"name\": \"%s\", \"calls\": %.2f, \"total\": %.4f, \"self\": %.4f}",
			"" if first else ",",
			z.name,
			z.calls,
			z.total,
			z.self,
		)
		first = false
	}
	fmt.sbprintf(&b, "\n  ]\n}\n")
	return strings.to_string(b)
}
