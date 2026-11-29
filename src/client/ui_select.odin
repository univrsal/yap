package client

import "core:strings"
import "core:unicode/utf8"
import mu "vendor:microui"

import "client:conn"

// Selecting text in the chat and the log with the mouse, and copying it with
// Ctrl+C.
//
// A panel's text is made up of items (a log line, a chat message's header or
// its body). They are numbered in the order they are shown, with numbers that
// stay the same from frame to frame (the chat's and the log's running totals).
// A place in the text is an item plus a byte offset into it. The selection
// runs from where the button went down (anchor) to where the pointer is now
// (focus), in whichever order they are.
//
// Nothing is stored about where text was drawn. Each frame, while the panel
// lays out its lines, select_line finds where the pointer is among them and
// paints the selected part, and select_item collects the selected text. That
// way the text is ready for Ctrl+C without going back over the panel.

Select_Panel :: enum {
	None,
	Chat,
	Log,
	// The thread windows' (ui_threads.odin), by slot.
	Thread_1,
	Thread_2,
	Thread_3,
	Thread_4,
}

#assert(int(Select_Panel.Thread_4) - int(Select_Panel.Thread_1) + 1 == conn.MAX_THREADS)

Text_Pos :: struct {
	item:   i64,
	offset: int, // byte offset into the item's text
}

Selection :: struct {
	panel:     Select_Panel, // the panel the selection is in; None for no selection
	anchor:    Text_Pos,
	focus:     Text_Pos,
	dragging:  bool,

	// This frame's state for the panel being drawn (select_begin to
	// select_end).
	drawing:   Select_Panel,
	pressed:   bool, // the button went down over the panel
	// A part of the next panel that a press doesn't start a selection in (a
	// button laid over it); set before select_begin.
	shield:    mu.Rect,
	hit:       Text_Pos, // the place under the pointer, so far
	found:     bool, // `hit` is set
	over_text: bool, // the pointer is on some text or a text box, so it shows an I-beam cursor
	text:      strings.Builder, // the selected text, for Ctrl+C
	last_item: i64, // the item that text was last added from
}

ui_select_destroy :: proc(ui: ^UI) {
	strings.builder_destroy(&ui.select.text)
}

// has_selection is whether any text in `panel` is selected.
has_selection :: proc(s: ^Selection, panel: Select_Panel) -> bool {
	return s.panel == panel && s.anchor != s.focus
}

// select_begin starts a panel's selectable text, inside mu.begin_panel.
select_begin :: proc(ui: ^UI, panel: Select_Panel) {
	ctx := &ui.ctx
	s := &ui.select
	s.drawing = panel
	s.found = false
	s.last_item = min(i64)
	strings.builder_reset(&s.text)
	body := mu.get_current_container(ctx).body
	s.pressed = .LEFT in ctx.mouse_pressed_bits && mu.mouse_over(ctx, body)
	if s.shield != {} && mu.rect_overlaps_vec2(s.shield, ctx.mouse_pos) {
		s.pressed = false
	}
	s.shield = {}
}

// select_end finishes the panel's text, just before mu.end_panel. A press
// starts a new selection, a drag moves its end, and Ctrl+C copies it. Dragging
// past the top or bottom scrolls the panel along.
select_end :: proc(ui: ^UI) {
	ctx := &ui.ctx
	s := &ui.select
	panel := s.drawing
	s.drawing = .None
	if s.pressed && s.found {
		s.panel = panel
		s.anchor, s.focus = s.hit, s.hit
		s.dragging = true
	}
	if s.panel != panel {
		return
	}
	if s.dragging {
		if .LEFT not_in ctx.mouse_down_bits {
			s.dragging = false
		} else if s.found {
			s.focus = s.hit
		}
	}
	if s.dragging {
		cnt := mu.get_current_container(ctx)
		body := cnt.body
		y := ctx.mouse_pos.y
		// microui keeps the scroll inside the content.
		if y < body.y {
			cnt.scroll.y -= max((body.y - y) / 2, 1)
		} else if y >= body.y + body.h {
			cnt.scroll.y += max((y - body.y - body.h) / 2, 1)
		}
	}
	// A focused text box handles Ctrl+C itself.
	if ctx.focus_id == 0 &&
	   .C in ctx.key_pressed_bits &&
	   .CTRL in ctx.key_down_bits &&
	   .ALT not_in ctx.key_down_bits &&
	   has_selection(s, panel) {
		ctx.key_pressed_bits -= {.C}
		set_clipboard(nil, strings.to_string(s.text))
	}
}

// select_item adds an item's selected text, if any, to what Ctrl+C copies.
// Call it once per item, in order.
select_item :: proc(ui: ^UI, item: i64, text: string) {
	s := &ui.select
	lo, hi, ok := selected_range(s, item, len(text))
	if !ok {
		return
	}
	if strings.builder_len(s.text) > 0 && item != s.last_item {
		strings.write_byte(&s.text, '\n')
	}
	strings.write_string(&s.text, text[lo:hi])
	s.last_item = item
}

// select_line handles one line of an item as it is drawn: text[start:end] at
// `pos`, in `font` (the style's if nil). It paints the selected part of the
// line (so call it before drawing the text) and works out whether the pointer
// is on the line or past it, which decides where a press or a drag lands.
// Lines that are side by side (a table's cells) each take the pointer only
// between `hit_from` and `hit_to`.
select_line :: proc(
	ui: ^UI,
	item: i64,
	text: string,
	start, end: int,
	pos: mu.Vec2,
	rich: ^Rich = nil,
	font: mu.Font = nil,
	hit_from: i32 = min(i32),
	hit_to: i32 = max(i32),
) {
	ctx := &ui.ctx
	s := &ui.select
	font := font if font != nil else ctx.style.font
	h := ctx.text_height(font)
	mouse := ctx.mouse_pos

	// A press or drag lands on the line the pointer is on or, failing that,
	// the last line above it, at the end of that line if the pointer is below
	// it. Above every line it lands at the start of the first line.
	if mouse.y >= pos.y && (mouse.x < hit_from || mouse.x >= hit_to) {
		// Beside this line: another cell of its row takes it.
	} else if mouse.y >= pos.y {
		if mouse.y < pos.y + h {
			if spans, shaped := line_spans(ctx, font, text, start, end, rich); shaped {
				// Right-to-left text: by where its characters are (ui_bidi.odin).
				s.hit = {item, bidi_offset_at(spans, start, end, f32(mouse.x - pos.x))}
			} else {
				s.hit = {item, offset_at(ctx, font, text, start, end, mouse.x - pos.x, rich)}
			}
			width := span_width(ctx, font, text, start, end, rich)
			if mouse.x >= pos.x &&
			   mouse.x < pos.x + width &&
			   mu.mouse_over(ctx, {pos.x, pos.y, width, h}) {
				s.over_text = true
			}
		} else {
			s.hit = {item, end}
		}
		s.found = true
	} else if !s.found {
		s.hit = {item, start}
		s.found = true
	}

	lo, hi, ok := selected_range(s, item, len(text))
	if !ok {
		return
	}
	a, b := max(lo, start), min(hi, end)
	if a >= b {
		return
	}
	if spans, shaped := line_spans(ctx, font, text, start, end, rich); shaped {
		// Right-to-left text: the stretches its selected characters are
		// drawn over (ui_bidi.odin).
		for r in bidi_ranges(spans, a, b) {
			x0, x1 := pos.x + round_px(r[0]), pos.x + round_px(r[1])
			mu.draw_rect(ctx, {x0, pos.y, x1 - x0, h}, theme.selection)
		}
		return
	}
	// Both edges are measured from the start of the line. Widths are whole
	// pixels, rounded up, so the width of text[a:b] by itself can differ by a
	// pixel from the distance between the two edges, and the far edge would
	// shift around as the near one moved.
	x0 := pos.x + span_width(ctx, font, text, start, a, rich)
	x1 := pos.x + span_width(ctx, font, text, start, b, rich)
	mu.draw_rect(ctx, {x0, pos.y, x1 - x0, h}, theme.selection)
}

// selected_range is the part of an item's text (`length` bytes long) that is
// selected in the panel being drawn.
@(private = "file")
selected_range :: proc(s: ^Selection, item: i64, length: int) -> (lo, hi: int, ok: bool) {
	if !has_selection(s, s.drawing) {
		return
	}
	first, last := s.anchor, s.focus
	if last.item < first.item || (last.item == first.item && last.offset < first.offset) {
		first, last = last, first
	}
	if item < first.item || item > last.item {
		return
	}
	lo = first.offset if item == first.item else 0
	hi = last.offset if item == last.item else length
	lo, hi = clamp(lo, 0, length), clamp(hi, 0, length)
	return lo, hi, lo < hi
}

// span_width is how wide text[a:b] is drawn: in `font`, or in its runs' faces
// for a message's text (`rich`, ui_rich_text.odin).
span_width :: proc(
	ctx: ^mu.Context,
	font: mu.Font,
	text: string,
	a, b: int,
	rich: ^Rich = nil,
) -> i32 {
	if rich != nil {
		return rich_width(ctx, rich, a, b)
	}
	return ctx.text_width(font, text[a:b])
}

// offset_at is the position in text[start:end] nearest to `x` pixels from its
// start, between two characters.
offset_at :: proc(
	ctx: ^mu.Context,
	font: mu.Font,
	text: string,
	start, end: int,
	x: i32,
	rich: ^Rich = nil,
) -> int {
	// Each character's edges are where the text up to that character ends, as
	// select_line paints them. Adding up the characters' own widths instead
	// would also add up their rounding and end up further left the longer the
	// line is.
	left: i32
	for ch, i in text[start:end] {
		next := start + i + utf8.rune_size(ch)
		right := span_width(ctx, font, text, start, next, rich)
		if x < (left + right) / 2 {
			return start + i
		}
		left = right
	}
	return end
}
