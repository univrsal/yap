package prof

import "core:time"

// Zones for profiling the UI thread (docs/design/render-perf.md): put
//
//	prof.zone("name")
//
// at the top of a proc (or a block), and while profiling is on, the time until
// the end of that scope is added to the zone, with how much of it was spent in
// zones inside it (so that its own, "self", time is known too). Zones nest.
// Names must be string literals (or otherwise live forever).
//
// Only the thread that turned profiling on is measured; zones on any other
// thread are ignored.
//
// Zones are only compiled in when building with -define:YAP_PROF=true.
// Otherwise every proc here is empty and a zone costs nothing; in such a build,
// -profile and -bench still time the frame's phases, just without zones.
// With them compiled in, a zone costs a check of a bool while profiling is
// off.

ENABLED :: #config(YAP_PROF, false)

Zone_Stat :: struct {
	name:  string,
	calls: int,
	total: time.Duration, // inclusive
	self:  time.Duration, // total less the zones inside it
}

MAX_ZONES :: 128
@(private = "file")
MAX_DEPTH :: 64

@(private = "file")
Open :: struct {
	id:    int,
	start: time.Tick,
	inner: time.Duration, // time spent in zones inside this one
}

@(private = "file")
State :: struct {
	zones: [MAX_ZONES]Zone_Stat,
	count: int,
	stack: [MAX_DEPTH]Open,
	depth: int,
}

@(private = "file")
g_state: State

// Set on the measured thread only.
@(private = "file", thread_local)
t_on: bool

// enable turns zones on or off for the calling thread.
enable :: proc(on: bool) {
	when ENABLED {
		t_on = on
		g_state.depth = 0
	}
}

enabled :: #force_inline proc "contextless" () -> bool {
	when ENABLED {
		return t_on
	} else {
		return false
	}
}

// zone opens a zone that ends with the enclosing scope.
@(deferred_out = zone_end)
zone :: #force_inline proc "contextless" (name: string) -> int {
	when ENABLED {
		if t_on {
			return zone_begin(name)
		}
	}
	return -1
}

// begin opens a zone that end closes, for a stretch that isn't a scope of
// its own.
begin :: #force_inline proc "contextless" (name: string) -> int {
	when ENABLED {
		if t_on {
			return zone_begin(name)
		}
	}
	return -1
}

end :: zone_end

@(private = "file")
zone_begin :: proc "contextless" (name: string) -> int {
	s := &g_state
	if s.depth >= MAX_DEPTH {
		return -1
	}
	id := zone_id(name)
	if id < 0 {
		return -1
	}
	s.stack[s.depth] = {id, time.tick_now(), 0}
	s.depth += 1
	return id
}

zone_end :: #force_inline proc "contextless" (id: int) {
	when ENABLED {
		if id >= 0 && t_on {
			zone_close(id)
		}
	}
}

@(private = "file")
zone_close :: proc "contextless" (id: int) {
	s := &g_state
	if s.depth == 0 {
		return
	}
	s.depth -= 1
	open := s.stack[s.depth]
	if open.id != id {
		return // unbalanced (enable was toggled inside a zone); drop it
	}
	d := time.tick_since(open.start)
	z := &s.zones[id]
	z.calls += 1
	z.total += d
	z.self += d - open.inner
	if s.depth > 0 {
		s.stack[s.depth - 1].inner += d
	}
}

@(private = "file")
zone_id :: proc "contextless" (name: string) -> int {
	s := &g_state
	for i in 0 ..< s.count {
		z := &s.zones[i]
		// Usually the same literal, so the pointers match.
		if raw_data(z.name) == raw_data(name) && len(z.name) == len(name) {
			return i
		}
	}
	for i in 0 ..< s.count {
		if s.zones[i].name == name {
			return i
		}
	}
	if s.count == MAX_ZONES {
		return -1
	}
	s.zones[s.count] = {
		name = name,
	}
	s.count += 1
	return s.count - 1
}

// take returns the zones' stats since the last take and starts them again
// from zero. The slice is valid until the next take. Call it between frames,
// outside of every zone.
take :: proc() -> []Zone_Stat {
	when !ENABLED {
		return nil
	}
	@(static) out: [MAX_ZONES]Zone_Stat
	s := &g_state
	n := s.count
	copy(out[:n], s.zones[:n])
	for &z in s.zones[:n] {
		z.calls, z.total, z.self = 0, 0, 0
	}
	return out[:n]
}

