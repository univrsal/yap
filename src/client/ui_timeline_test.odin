#+build !wasi
package client

import "core:testing"
import mu "vendor:microui"

import "client:conn"
import "common:proto"

@(private = "file")
Timeline_Test :: struct {
	ui:  ^UI,
	st:  UI_Timeline,
	key: conn.Timeline_Key,
	cnt: ^mu.Container, // the timeline's panel
}

// timeline_test_start makes a timeline of `count` messages, each a block of
// its own, all of them loaded.
@(private = "file")
timeline_test_start :: proc(count: int) -> ^Timeline_Test {
	tt := new(Timeline_Test)
	tt.ui = new(UI)
	tt.ui.view = &tt.ui.no_view
	mu.init(&tt.ui.ctx)
	tt.ui.ctx.text_width = proc(font: mu.Font, s: string) -> i32 {return i32(len(s)) * 8}
	tt.ui.ctx.text_height = proc(font: mu.Font) -> i32 {return 16}
	tt.key = {
		conv = 1,
	}
	tl := conn.View_Timeline {
		have_oldest = true,
		have_newest = true,
	}
	for i in 0 ..< count {
		append(
			&tl.messages,
			conn.View_Message {
				id     = proto.Msg_Id(i + 1),
				sender = 1,
				time   = proto.Unix_Ms(i * 600_000), // ten minutes apart: not merged
				kind   = .Text,
				text   = "hello there",
			},
		)
	}
	tt.ui.view.timelines[tt.key] = tl
	return tt
}

@(private = "file")
timeline_test_end :: proc(tt: ^Timeline_Test) {
	delete(tt.ui.view.timelines[tt.key].messages)
	delete(tt.ui.view.timelines)
	delete(tt.st.layouts)
	delete(tt.st.roots_asked)
	ui_select_destroy(tt.ui)
	free(tt.ui)
	free(tt)
}

// timeline_test_frame draws a frame of the timeline in a window that is
// `rect`, which only counts in the first frame (as for any microui window).
@(private = "file")
timeline_test_frame :: proc(tt: ^Timeline_Test, rect := mu.Rect{0, 0, 400, 300}, below: i32 = 0) {
	ctx := &tt.ui.ctx
	mu.begin(ctx)
	if mu.begin_window(ctx, "w", rect, {.NO_TITLE, .NO_RESIZE, .NO_CLOSE}) {
		// `below` is room left under the timeline, as for the composer.
		mu.layout_row(ctx, {-1}, -1 - below)
		timeline(tt.ui, &tt.st, tt.key)
		tt.cnt = mu.get_container(ctx, "timeline") // TIMELINE_PANEL
		mu.end_window(ctx)
	}
	mu.end(ctx)
}

// Dragging the scrollbar of a timeline only a little taller than its panel
// up a pixel at a time, which moves it only a pixel or two, leaves the end
// rather than going back to it in the next frame. Dragging it back down to
// the end follows the end again.
@(test)
test_timeline_slow_drag_leaves_end :: proc(t: ^testing.T) {
	tt := timeline_test_start(8)
	defer timeline_test_end(tt)
	ctx := &tt.ui.ctx
	for _ in 0 ..< 3 {
		timeline_test_frame(tt)
	}
	at_end := tt.cnt.scroll.y
	testing.expect(t, at_end > 30)
	testing.expect(t, tt.st.follow)

	body := tt.cnt.body
	x, y := body.x + body.w + ctx.style.scrollbar_size / 2, body.y + body.h - 10
	mu.input_mouse_move(ctx, x, y)
	timeline_test_frame(tt)
	mu.input_mouse_down(ctx, x, y, .LEFT)
	timeline_test_frame(tt)
	for _ in 0 ..< 20 {
		y -= 1
		mu.input_mouse_move(ctx, x, y)
		timeline_test_frame(tt)
	}
	testing.expect(t, tt.cnt.scroll.y <= at_end - 20)
	testing.expect(t, !tt.st.follow)
	timeline_test_frame(tt) // and it stays there
	testing.expect(t, tt.cnt.scroll.y <= at_end - 20)

	for _ in 0 ..< 40 {
		y += 1
		mu.input_mouse_move(ctx, x, y)
		timeline_test_frame(tt)
	}
	testing.expect_value(t, tt.cnt.scroll.y, at_end)
	testing.expect(t, tt.st.follow)
}

// A minimized window is laid out a few pixels wide (Windows reports its
// size as 237x39), which leaves the timeline less than no width. A message
// with reactions must still be drawn, rather than its chips being put in a
// row that was never started.
@(test)
test_timeline_reactions_without_width :: proc(t: ^testing.T) {
	tt := timeline_test_start(3)
	defer timeline_test_end(tt)
	m := &(&tt.ui.view.timelines[tt.key]).messages[1]
	append(
		&m.reactions,
		conn.Reaction{emoji = "👍", count = 2},
		conn.Reaction{emoji = "🎉", count = 1},
	)
	defer delete(m.reactions)
	for _ in 0 ..< 3 {
		timeline_test_frame(tt, {0, 0, 20, 10})
	}
	testing.expect(t, tt.cnt != nil)
}

// A picture shown in the text takes the room that the layout cache says: the
// cache and what is drawn agree about a message's height with and without it.
@(test)
test_timeline_inline_picture_height :: proc(t: ^testing.T) {
	content :: proc(text: string, files: []conn.Msg_File) -> (drawn, cached: i32) {
		tt := timeline_test_start(1)
		defer timeline_test_end(tt)
		m := &(&tt.ui.view.timelines[tt.key]).messages[0]
		m.text = text
		m.files = files
		for _ in 0 ..< 3 {
			timeline_test_frame(tt, {0, 0, 400, 2000})
		}
		_, l, _, _ := map_entry(&tt.st.layouts, m.id)
		return tt.cnt.content_size.y, l.height
	}
	files := []conn.Msg_File{{blob = 1, size = 100, name = "a.png", width = 200, height = 100}}
	plain_drawn, plain_cached := content("before after", nil)
	// The same words, with the picture between them.
	inline_drawn, inline_cached := content("before\n<img:a.png>\nafter", files)
	// What is drawn beyond the cached height is the same whatever the message has.
	testing.expect_value(t, inline_drawn - inline_cached, plain_drawn - plain_cached)
	// The picture (100 high, and its spacing) and one more line of text are in it.
	testing.expect(t, inline_cached > plain_cached + 100)
}

// minimize_and_restore draws a few frames of the window as Windows lays out a
// minimized one (237x39, which leaves the timeline less than no height under
// what is below it), then a few at its usual size again.
@(private = "file")
minimize_and_restore :: proc(tt: ^Timeline_Test) {
	win := mu.get_container(&tt.ui.ctx, "w")
	normal := win.rect
	win.rect = {0, 0, 237, 39}
	for _ in 0 ..< 3 {
		timeline_test_frame(tt, below = 150)
	}
	win.rect = normal
	for _ in 0 ..< 3 {
		timeline_test_frame(tt, below = 150)
	}
}

// Messages long enough to wrap, the more so the narrower the window.
@(private = "file")
long_messages :: proc(tt: ^Timeline_Test) {
	for &m in (&tt.ui.view.timelines[tt.key]).messages {
		m.text = "a message that is long enough to wrap onto a few lines when the window is narrow, and onto very many when it is minimized"
	}
}

// Minimizing and restoring a timeline that was at its end leaves it there.
@(test)
test_timeline_minimize_keeps_end :: proc(t: ^testing.T) {
	tt := timeline_test_start(60)
	defer timeline_test_end(tt)
	long_messages(tt)
	for _ in 0 ..< 3 {
		timeline_test_frame(tt, below = 150)
	}
	testing.expect(t, tt.st.follow)
	at_end := tt.cnt.scroll.y
	minimize_and_restore(tt)
	testing.expect_value(t, tt.cnt.scroll.y, at_end)
	testing.expect(t, tt.st.follow)
}

// Scrolled up into the history, minimizing and restoring keeps the same
// message at the top.
@(test)
test_timeline_minimize_keeps_place :: proc(t: ^testing.T) {
	tt := timeline_test_start(60)
	defer timeline_test_end(tt)
	long_messages(tt)
	for _ in 0 ..< 3 {
		timeline_test_frame(tt, below = 150)
	}
	tt.cnt.scroll.y -= 500
	for _ in 0 ..< 3 {
		timeline_test_frame(tt, below = 150)
	}
	testing.expect(t, !tt.st.follow)
	place, anchor := tt.cnt.scroll.y, tt.st.anchor
	minimize_and_restore(tt)
	testing.expect_value(t, tt.st.anchor, anchor)
	testing.expect_value(t, tt.cnt.scroll.y, place)
}
