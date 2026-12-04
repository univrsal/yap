package client

import "client:conn"
import "client:render"
import "client:settings"
import "common:proto"
import log "common:wlog"
import "core:fmt"
import "core:strings"
import "core:sync"
import mu "vendor:microui"
import "client:prof"

// Channels in the UI (conn/convs.odin is the network's end of it).
//
//   - The list down the left of the session screen: the channels we're
//     subscribed to, the home channel first unless we have put them in our
//     own order, with the number of unread messages in each (dimmer for a
//     muted channel). In front of each name is what kind of channel it is: a
//     '#' for one with only text, and a '#' with a speaker for one with a
//     voice room too. Clicking a channel shows its chat and does nothing else.
//     Dragging it puts it somewhere else in the list (channel_drag), which is
//     kept on the server so that the list is in that order on every device.
//     Right-clicking one opens its menu (how much it may interrupt, its
//     settings, leaving it). Under each channel are the people in its voice
//     room. At the list's foot, whichever way it is scrolled, is the button to
//     the Join a channel window.
//   - The line above the chat: which channel it is, and the button that
//     joins or leaves its voice room. Looking at a channel and talking in
//     it are two separate things, and that button is the only place where they meet.
//   - The Join a channel window: finding a channel we aren't in by its name or
//     topic, and joining it. Making and changing channels is in the settings
//     (ui_channel_settings.odin), and leaving one or how much it may interrupt
//     is in its menu.
//
// Where the window is too narrow for the list beside the chat (a phone),
// the two take turns: the list, or the chat with a way back to the list.

UI_Channels :: struct {
	// The Join a channel window, and what is typed in it to find a channel,
	// which is asked for again whenever it changes.
	open:       bool,
	placed:     bool,
	find:       Pager,
	// In a narrow window: the list is showing instead of the chat.
	show_list:  bool,
	// The channel whose menu is open (see channel_menu), and whether it was
	// right-clicked in this frame.
	menu_conv:  proto.Conv_Id,
	menu_asked: bool,
	// The channel that was pressed in the list, and where (see
	// channel_drag). It is being dragged once the pointer has moved
	// DRAG_START.
	drag:       proto.Conv_Id,
	drag_y:     i32,
	dragging:   bool,
}

@(private = "file")
CHANNEL_MENU :: "channel menu"
@(private = "file")
CHANNEL_MENU_WIDTH :: 200

// The channel list's rows are in a bigger font (render.LIST_FONT), with this
// much room above and below the text, and this far apart. They are at least a
// control's height, which on a phone is a fingertip's (style_apply).
@(private = "file")
CHANNEL_ROW_PADDING :: 6
@(private = "file")
CHANNEL_ROW_GAP :: 2
// How far the people in a voice room are indented under its channel.
@(private = "file")
MEMBER_INDENT :: 16

@(private = "file")
CHANNELS_WINDOW :: "Join a channel"
@(private = "file")
JOIN_BUTTON :: 80

// notes_conv is our notes on the shown server, the DM with ourselves, or 0 if
// we have none yet. Call with the View locked.
notes_conv :: proc(v: ^conn.View) -> proto.Conv_Id {
	for dm in v.dms {
		if dm.count == 0 && dm.with == v.me && v.me != 0 {
			return dm.id
		}
	}
	return 0
}

// viewing_notes is whether the chat shows our notes. Call with the View locked.
viewing_notes :: proc(v: ^conn.View) -> bool {
	return v.viewing != 0 && v.viewing == notes_conv(v)
}

// rights_here is what we may do in the conversation being shown: a channel's
// rights as the server told us, or everything but Voice in a DM. Call with the
// View locked.
rights_here :: proc(v: ^conn.View) -> proto.Conv_Rights {
	return rights_in(v, v.viewing)
}

// rights_in is what we may do in one of our conversations (see rights_here).
rights_in :: proc(v: ^conn.View, conv: proto.Conv_Id) -> proto.Conv_Rights {
	for ch in v.channels {
		if ch.id == conv {
			return ch.rights
		}
	}
	return proto.conv_rights_default(.DM, {})
}

// channel_list is the panel of our channels, with who is talking in each.
// Call with the View locked.
channel_list :: proc(ui: ^UI) {
	prof.zone("channel_list")
	ctx := &ui.ctx
	v := ui.view

	// The list, with the way to the rest of the channels at its foot.
	mu.layout_begin_column(ctx)
	defer mu.layout_end_column(ctx)
	// And under it, the voice panel. In a narrow window that is across the
	// screen instead (see session_screen).
	panel_h := 0 if ui.narrow else voice_panel_height(ui)
	mu.layout_row(ctx, {-1}, -(panel_h + 1))
	area := mu.layout_next(ctx)

	// The rows scroll in a panel, over the button, which stays put. Neither
	// has a frame: the sidebar's color sets them apart (content_surface).
	pad := ctx.style.padding
	button_h := ctx.style.size.y + 2 * pad
	mu.layout_set_next(ctx, {area.x, area.y, area.w, area.h - button_h - pad}, false)
	mu.begin_panel(ctx, "channels", {.NO_FRAME})
	if len(v.channels) == 0 {
		spinner_row(ui) // the channel list, on its way
	}
	channel_rows(ui)
	mu.end_panel(ctx)
	// Our notes and bookmarks are buttons with an icon, left of the one for
	// the other channels.
	foot := mu.Rect{area.x + pad, area.y + area.h - button_h - pad, area.w - 2 * pad, button_h}
	icon_w := max(button_h, icon_button_w(ctx))
	if len(v.channels) > 0 {
		viewing := viewing_notes(v) && !ui.narrow
		mu.layout_set_next(ctx, {foot.x, foot.y, icon_w, foot.h}, false)
		if .SUBMIT in
		   icon_button(ui, "notes", .Text_File, NOTES_NAME, theme.accent if viewing else {}) {
			view_notes(ui, v)
		}
		mu.layout_set_next(ctx, {foot.x + icon_w + pad, foot.y, icon_w, foot.h}, false)
		if .SUBMIT in
		   icon_button(
			   ui,
			   "bookmarks",
			   .Bookmark,
			   BOOKMARKS_NAME,
			   theme.accent if ui.bookmarks.open else {},
		   ) {
			toggle_bookmarks(ui)
		}
		foot.x += 2 * (icon_w + pad)
		foot.w -= 2 * (icon_w + pad)
	}
	mu.layout_set_next(ctx, foot, false)
	if .SUBMIT in button(ctx, "Join a channel...") {
		open_channels(ui)
	}

	if !ui.narrow {
		voice_panel(ui)
	}
}

// channel_rows is a row for each of our channels in the list, each followed
// by the people in its voice room. Our notes (the DM with ourselves on this
// server, which only we see; it is opened the first time it is clicked) and
// our bookmarks (whose window the button opens and closes, ui_bookmarks.odin)
// are buttons at the foot of the list (channel_list). Call with the View
// locked.
@(private = "file")
channel_rows :: proc(ui: ^UI) {
	ctx := &ui.ctx
	v := ui.view
	// The rows close together, and so the people in a voice room under its
	// channel. Only here: the rest of the list, and the voice panel under
	// it, are spaced as everything else (voice_panel_height counts on that).
	saved_spacing := ctx.style.spacing
	ctx.style.spacing = CHANNEL_ROW_GAP
	defer ctx.style.spacing = saved_spacing
	row_h := max(
		ctx.text_height(render.LIST_FONT) + 2 * CHANNEL_ROW_PADDING,
		ctx.style.size.y + 2 * ctx.style.padding,
	)
	// Each channel's row with the people under it, for dragging.
	blocks := make([]mu.Rect, len(v.channels), context.temp_allocator)
	c := &ui.channels
	for ch, i in v.channels {
		mu.push_id(ctx, uintptr(ch.id))
		defer mu.pop_id(ctx)

		mu.layout_row(ctx, {-1}, row_h)
		viewing := ch.id == v.viewing
		// Unread and notifying: brighter, as well as showing the count. A
		// channel that is only for mentions or muted stays quiet.
		saved := ctx.style.colors[.TEXT]
		if ch.unread > 0 && ch.notify == .All {
			ctx.style.colors[.TEXT] = theme.unread_text
		}
		if c.dragging && c.drag == ch.id {
			ctx.style.colors[.TEXT] = theme.dim
		}
		saved_font := ctx.style.font
		ctx.style.font = render.LIST_FONT
		// When narrow, the list is all there is on screen, so no channel is open.
		// What kind of channel it is: text only, or with a voice room too.
		icon := render.Icon.Channel if .Text_Only in ch.flags else render.Icon.Voice_Channel
		// A private channel has a lock at the row's right end, left of which
		// go the badges.
		end_icon: Maybe(render.Icon) = render.Icon.Lock if ch.private else nil
		clicked :=
			.SUBMIT in
			list_row(
				ctx,
				"view",
				ch.name,
				viewing && !ui.narrow,
				accent = true,
				icon = icon,
				end_icon = end_icon,
			)
		lock_w := list_row_end_w(ctx) if ch.private else 0
		ctx.style.font = saved_font
		ctx.style.colors[.TEXT] = saved
		if ctx.hover_id == mu.get_id(ctx, "view") && .RIGHT in ctx.mouse_pressed_bits {
			ui.channels.menu_conv, ui.channels.menu_asked = ch.id, true
		}
		if ch.unread > 0 {
			w := unread_badge(ctx, ctx.last_rect, ch.unread, ch.notify != .All, lock_w)
			if ch.mentions > 0 {
				mention_badge(ctx, ctx.last_rect, ch.mentions, w)
			}
		}
		if clicked {
			view_channel(ui, v, ch)
			// Pressed with the mouse: it may be dragged too. Not on a touch
			// screen, where a drag scrolls the list.
			if ctx.mouse_pressed_bits == {.LEFT} && !ui.touched && !ui.narrow {
				c.drag, c.drag_y, c.dragging = ch.id, ctx.mouse_pos.y, false
			}
		}
		block := ctx.last_rect
		mu.get_layout(ctx).indent += MEMBER_INDENT
		for m in ch.members {
			member_row(ui, m)
		}
		mu.get_layout(ctx).indent -= MEMBER_INDENT
		// The channel and the people under it, where someone being dragged
		// can be dropped (ui_voice_drag.odin).
		block.h = ctx.last_rect.y + ctx.last_rect.h - block.y
		voice_drag_target(ui, ch, block)
		blocks[i] = block
	}
	channel_drag(ui, blocks)
}

// channel_drag follows a channel being dragged in the list, as the rail does
// its servers (rail_drag): while the button is down, a line shows where it
// would go. When the button is released over the list, it moves there, and
// the list's new order is kept on the server, for all of our devices
// (conn.SETTING_CHANNEL_ORDER). Released elsewhere, or with Escape, it stays
// where it was. `blocks` is each channel's row with the people under it, in
// the order of v.channels. Call with the View locked, inside the list's panel.
@(private = "file")
channel_drag :: proc(ui: ^UI, blocks: []mu.Rect) {
	ctx := &ui.ctx
	c := &ui.channels
	v := ui.view
	if c.drag == 0 {
		return
	}
	from := -1
	for ch, i in v.channels {
		if ch.id == c.drag {
			from = i
		}
	}
	if from < 0 || .Escape in ui.keys && c.dragging {
		if from >= 0 {
			ui.keys -= {.Escape}
		}
		c.drag, c.dragging = 0, false
		return
	}
	p := ctx.mouse_pos
	if !c.dragging && abs(p.y - c.drag_y) >= DRAG_START {
		c.dragging = true
	}
	// Where it would go: before the first channel whose middle is below the
	// pointer.
	to := 0
	for b in blocks {
		if b.y + b.h / 2 < p.y {
			to += 1
		}
	}
	// Only over the list, which has scrolled out of sight what isn't in it.
	over := inside(mu.get_clip_rect(ctx), p)
	moves := over && to != from && to != from + 1
	if .LEFT in ctx.mouse_down_bits {
		if c.dragging && moves {
			// Halfway between two channels, or under the last one.
			gap := i32(CHANNEL_ROW_GAP)
			line_y: i32
			if to < len(blocks) {
				line_y = blocks[to].y - gap / 2
			} else {
				last := blocks[len(blocks) - 1]
				line_y = last.y + last.h + gap / 2
			}
			r := blocks[from]
			mu.draw_rect(ctx, {r.x, line_y - 1, r.w, 3}, theme.mark)
		}
		return
	}
	// Released.
	moved, dragging := c.drag, c.dragging
	c.drag, c.dragging = 0, false
	if !dragging || !moves {
		return
	}
	if to > from {
		to -= 1
	}
	ids := make([dynamic]proto.Conv_Id, 0, len(v.channels), context.temp_allocator)
	for ch in v.channels {
		append(&ids, ch.id)
	}
	ordered_remove(&ids, from)
	inject_at(&ids, to, moved)
	log.debugf("ui: move %q to place %d in the channel list", v.channels[from].name, to)
	// The whole list, so that it stays in this order whatever the server's
	// order does. The list is shown in it at once (conn.setting_put).
	command(
		ui,
		conn.Setting_Command {
			key = strings.clone(conn.SETTING_CHANNEL_ORDER),
			value = conn.channel_order_value(ids[:]),
		},
	)
}

// NOTES_NAME is what our notes are called in the channel list and the header.
@(private = "file")
NOTES_NAME :: "Notes to self"

// conversation_header is the line above the chat: which channel it is, the
// button for its pinned messages, and the one for its voice room. In a
// narrow window it also leads back to the list. Our notes have no members to
// show and no voice room. Call with the View locked.
conversation_header :: proc(ui: ^UI, narrow: bool) {
	prof.zone("conversation_header")
	ctx := &ui.ctx
	v := ui.view
	ch := conn.viewed_channel(v)
	notes := ch == nil && viewing_notes(v)

	// The members' button is not there while they are pinned down the side,
	// and neither is the search's, which is a box above them then
	// (search_box). The voice room's button is only there where we may talk,
	// left of the others so they stay put. Beside the pins, the messages with
	// files (files_button).
	pinned := ui.profiles.members_pinned && !narrow
	in_it := ch != nil && v.my_room == ch.id
	voice := ch != nil && (.Voice in ch.rights || in_it)
	buttons: i32 = 2 + (0 if pinned else 2) + (1 if voice else 0)
	if notes {
		buttons = 2 + (0 if pinned else 1)
	}
	right := buttons * icon_button_w(ctx) + buttons * ctx.style.spacing + 1
	widths := make([dynamic]i32, context.temp_allocator)
	if narrow {
		append(&widths, 40)
	}
	append(&widths, -right)
	header_pad(ui)
	layout := mu.get_layout(ctx)
	layout.indent += CONV_HEADER_PAD
	defer layout.indent -= CONV_HEADER_PAD
	for _ in 0 ..< buttons {
		append(&widths, icon_button_w(ctx))
	}
	mu.layout_row(ctx, widths[:])
	if narrow && .SUBMIT in icon_button(ui, "to list", .Back, "Channels") {
		ui.channels.show_list = true
	}
	if ch == nil && !notes {
		for _ in 0 ..< buttons + 1 {
			mu.label(ctx, "")
		}
		return
	}
	defer header_line_below(ui)

	// The name and the topic (not in a narrow window, where the list is a
	// button away), and what is going on.
	status, status_color := chat_status(ui)
	switch {
	case narrow:
		header_line(ctx, mu.layout_next(ctx), "", {}, "", status, status_color)
	case notes:
		header_line(
			ctx,
			mu.layout_next(ctx),
			NOTES_NAME,
			theme.viewing,
			"Only you see this",
			status,
			status_color,
		)
	case:
		name := fmt.tprintf("# %s", ch.name)
		header_line(ctx, mu.layout_next(ctx), name, theme.viewing, ch.topic, status, status_color)
	}
	if notes {
		pins_button(ui)
		files_button(ui)
		if !pinned {
			search_button(ui)
		}
		return
	}
	if !pinned {
		members_button(ui)
	}
	if voice {
		voice_button(ui, ch^, in_it)
	}
	pins_button(ui)
	files_button(ui)
	if !pinned {
		search_button(ui)
	}
}

// voice_button joins the channel's voice room, or leaves it while we are
// `in_it`. Call with the View locked.
@(private = "file")
voice_button :: proc(ui: ^UI, ch: conn.View_Channel, in_it: bool) {
	v := ui.view
	hint: string
	color := mu.Color{}
	switch {
	case v.voice_pending:
		hint = "Joining call..."
	case in_it:
		hint = "Stop talking in this channel"
		color = theme.off
	case:
		hint = "Talk in this channel"
		if v.my_room != 0 {
			hint = "Talk in this channel instead of the one you're in"
		}
	}
	if .SUBMIT in icon_button(ui, "voice", .Phone, hint, color) && !v.voice_pending {
		if in_it {
			log.debugf("ui: leave voice of %q", ch.name)
			command(ui, conn.Voice_Command{})
		} else {
			join_voice(ui, ch)
		}
	}
}

// view_channel shows the channel `ch` of the shown server, as clicking it in
// the list does. Call with the View locked.
view_channel :: proc(ui: ^UI, v: ^conn.View, ch: conn.View_Channel) {
	if ch.id != v.viewing {
		log.debugf("ui: view %q", ch.name)
		command(ui, conn.View_Command{conv = ch.id})
		// Where to start the next time we are on this server.
		if settings.set_joined_channel(&ui.settings, v.server, ch.name) {
			ui.settings_dirty = true
		}
	}
	// In a narrow window, picking a channel is also how to get to it.
	ui.channels.show_list = false
}

// view_notes shows our notes on the shown server, as clicking them in the list
// does. Call with the View locked.
view_notes :: proc(ui: ^UI, v: ^conn.View) {
	if !viewing_notes(v) {
		log.debug("ui: view notes")
		command(ui, conn.Notes_Command{})
	}
	ui.channels.show_list = false
}

// join_voice joins the voice room of the channel `ch` of the shown server,
// leaving one on another server. Call with the View locked.
join_voice :: proc(ui: ^UI, ch: conn.View_Channel) {
	log.debugf("ui: join voice of %q", ch.name)
	leave_voice_elsewhere(ui)
	command(ui, conn.Voice_Command{conv = ch.id})
}

// unread_badge draws a count of unread messages at the right end of
// `r`, leaving `taken` of it, and returns how much of the row it and that
// took.
@(private = "file")
unread_badge :: proc(ctx: ^mu.Context, r: mu.Rect, count: int, muted: bool, taken: i32) -> i32 {
	return badge(
		ctx,
		r,
		conn.unread_count(count),
		theme.muted_badge if muted else theme.unread_badge,
		theme.dim if muted else theme.badge_text,
		taken,
	)
}

// mention_badge draws how many of the unread messages mention us, in front of
// the unread count, which took `taken` of the row's end. It is shown for a muted
// channel too, because a mention is still a mention.
@(private = "file")
mention_badge :: proc(ctx: ^mu.Context, r: mu.Rect, count: int, taken: i32) {
	badge(
		ctx,
		r,
		fmt.tprintf("@%s", conn.unread_count(count)),
		theme.mention_badge,
		theme.mention,
		taken,
	)
}

// badge draws `text` in a little box at the right end of `r`, leaving
// `taken` of it, and returns how much more it took.
@(private = "file")
badge :: proc(
	ctx: ^mu.Context,
	r: mu.Rect,
	text: string,
	background, color: mu.Color,
	taken: i32,
) -> i32 {
	font := ctx.style.font
	w := ctx.text_width(font, text) + 10
	h := ctx.text_height(font) + 2
	b := mu.Rect{r.x + r.w - w - 4 - taken, r.y + (r.h - h) / 2, w, h}
	// A pill.
	render.draw_rounded(ctx, b, background, h / 2)
	mu.draw_text(ctx, font, text, {b.x + 5, b.y + 1}, color)
	return taken + w + 4
}

// unread_total is how many messages are unread in the channels that notify
// for everything and in the DMs that aren't muted, for the window's title and
// the tray. A channel that is muted or only for mentions doesn't count: its
// mentions are counted on their own. Call with the View locked.
unread_total :: proc(s: ^settings.Settings, v: ^conn.View) -> (n: int) {
	for ch in v.channels {
		if ch.notify == .All {
			n += ch.unread
		}
	}
	return n + dm_unread(s, v)
}

@(private = "file")
NOTIFY_LABELS := [proto.Notify_Level]string {
	.All      = "Notify: all",
	.Mentions = "Mentions only",
	.None     = "Muted",
}

// channel_menu is a channel's menu, opened by right-clicking it in the
// list: how much it may interrupt (clicking cycles through the choices), its
// settings for those who may change them, its name and topic and no longer
// being its admin for its admins (ui_channel_edit.odin), putting the list
// back in the server's order if we have our own (channel_drag), and leaving
// it.
// It is drawn after the list, with the View locked.
channel_menu :: proc(ui: ^UI) {
	ctx := &ui.ctx
	c := &ui.channels
	if c.menu_asked {
		c.menu_asked = false
		mu.open_popup(ctx, CHANNEL_MENU)
	}
	if cnt := mu.get_container(ctx, CHANNEL_MENU, {.CLOSED}); cnt != nil && cnt.open {
		w, h := i32(ui.metrics.logical_w), i32(ui.metrics.logical_h)
		cnt.rect.x = clamp(cnt.rect.x, 0, max(w - cnt.rect.w, 0))
		cnt.rect.y = clamp(cnt.rect.y, 0, max(h - cnt.rect.h, 0))
	}
	if !begin_popup(ui, CHANNEL_MENU) {
		return
	}
	defer mu.end_popup(ctx)
	close :: proc(ctx: ^mu.Context) {
		mu.get_current_container(ctx).open = false
	}
	v := ui.view
	ch: ^conn.View_Channel
	for &each in v.channels {
		if each.id == c.menu_conv {
			ch = &each
		}
	}
	// Left, or gone, under the menu.
	if ch == nil {
		close(ctx)
		return
	}

	mu.layout_row(ctx, {CHANNEL_MENU_WIDTH})
	dim_label(ctx, ch.name)
	if .SUBMIT in
	   stable_button_hint(
		   ui,
		   "notify",
		   NOTIFY_LABELS[ch.notify],
		   "How much this channel may interrupt: click to change",
	   ) {
		next := proto.Notify_Level((int(ch.notify) + 1) % len(proto.Notify_Level))
		command(ui, conn.Notify_Command{conv = ch.id, notify = next})
	}
	if .Manage_Channels in v.permissions &&
	   .SUBMIT in stable_button(ctx, "settings", "Settings...") {
		open_channel_settings(ui, ch.id) // ui_channel_settings.odin
		close(ctx)
	}
	if ch.admin &&
	   .Manage_Channels not_in v.permissions &&
	   .SUBMIT in stable_button(ctx, "name and topic", "Name and topic...") {
		open_channel_edit(ui, ch^)
		close(ctx)
	}
	if ch.admin && .SUBMIT in stable_button(ctx, "stop admin", "Stop being its admin") {
		command(ui, conn.Conv_Admin_Command{conv = ch.id, account = v.me, on = false})
		close(ctx)
	}
	// Our own order of the list (channel_drag), back to the server's.
	if conn.SETTING_CHANNEL_ORDER in v.shared &&
	   .SUBMIT in stable_button(ctx, "reset order", "Reset channel order") {
		command(
			ui,
			conn.Setting_Command {
				key = strings.clone(conn.SETTING_CHANNEL_ORDER),
				value = strings.clone(""),
			},
		)
		close(ctx)
	}
	if !ch.home && .SUBMIT in stable_button(ctx, "unsubscribe", "Unsubscribe") {
		command(ui, conn.Subscribe_Command{conv = ch.id, on = false})
		close(ctx)
	}
}

// voice_room_name is the channel whose voice room we're in, or "".
// Call with the View locked.
voice_room_name :: proc(v: ^conn.View) -> string {
	if v.my_room == 0 {
		return ""
	}
	if proto.room_call(proto.Room(v.my_room)) != 0 {
		return "a call"
	}
	for ch in v.channels {
		if ch.id == v.my_room {
			return ch.name
		}
	}
	// One a moderator moved us into (conn/moderation.odin).
	if v.guest_name != "" {
		return v.guest_name
	}
	// A channel we're talking in without being subscribed to it.
	return "another channel"
}

open_channels :: proc(ui: ^UI) {
	ui.channels.open = true
	ui.channels.placed = false
	browse(ui, 0)
}

// browse asks for the page of channels to join that starts at `offset`,
// among those that match what is typed.
@(private = "file")
browse :: proc(ui: ^UI, offset: int) {
	command(
		ui,
		conn.Browse_Command {
			query = strings.clone(pager_query(&ui.channels.find)),
			offset = offset,
			limit = PAGE_ROWS,
		},
	)
}

// channels_window is the floating window for joining a channel: what is typed
// in it is looked for in the names and topics of the channels we aren't in,
// which the server answers a page at a time. Call with the View unlocked.
channels_window :: proc(ui: ^UI, window_w, window_h: i32) {
	c := &ui.channels
	if !c.open {
		return
	}
	ctx := &ui.ctx
	v := ui.view
	sync.guard(&v.mutex)
	if v.status != .Connected || v.login.state != .Done {
		c.open = false
		return
	}

	if !c.placed {
		c.placed = true
		w := clamp(window_w - 40, 240, 460)
		h := clamp(window_h - 40, 200, 520)
		if cnt := mu.get_container(ctx, CHANNELS_WINDOW); cnt != nil {
			cnt.rect = {(window_w - w) / 2, (window_h - h) / 2, w, h}
			cnt.open = true
			cnt.scroll = {}
			mu.bring_to_front(ctx, cnt)
			// The click that opened it would raise the window behind at
			// the end of the frame (see image_viewer).
			ctx.hover_root, ctx.next_hover_root = cnt, cnt
		}
	}
	if !mu.begin_window(ctx, CHANNELS_WINDOW, {}) {
		c.open = false // closed with the title bar's button
		return
	}
	keep_in_window(ui) // dragged: kept below the top bar, on screen
	defer mu.end_window(ctx)

	if pager_search(ui, &c.find, "Search by name or topic") {
		browse(ui, 0)
	}
	if len(v.browse) == 0 {
		text := "Asking the server..."
		if v.browse_count > 0 {
			text =
				"You're in every channel you can join." if pager_query(&c.find) == "" else "No channel you aren't in has that in its name or topic."
		}
		mu.layout_row(ctx, {-1})
		dim_note(ctx, text)
	}
	for e in v.browse {
		mu.push_id(ctx, uintptr(e.id))
		defer mu.pop_id(ctx)
		mu.layout_row(ctx, {-(JOIN_BUTTON + ctx.style.spacing + 1), JOIN_BUTTON})
		channel_label(ctx, e.name, e.topic)
		if .SUBMIT in stable_button(ctx, "join", "Join", {.ALIGN_CENTER}) {
			command(ui, conn.Subscribe_Command{conv = e.id, on = true})
		}
	}
	if offset, turned := pager_footer_open(ui, v.browse_offset, len(v.browse), v.browse_more);
	   turned {
		browse(ui, offset)
	}

	// Where the rest of what this window used to do went.
	if v.permissions & {.Create_Channels, .Manage_Channels} != {} {
		mu.layout_row(ctx, {-1})
		mu.label(ctx, "")
		mu.layout_row(ctx, {-1})
		if .SUBMIT in
		   stable_button(ctx, "channel settings", "Make or change channels...", {.ALIGN_CENTER}) {
			c.open = false
			open_channel_settings(ui, 0)
		}
	}
}

// channel_label is a channel's name and, dimmer and as far as there is
// room, its topic, in the next layout cell.
@(private = "file")
channel_label :: proc(ctx: ^mu.Context, name, topic: string) {
	r := mu.layout_next(ctx)
	font := ctx.style.font
	y := r.y + (r.h - ctx.text_height(font)) / 2
	mu.push_clip_rect(ctx, r)
	mu.draw_text(ctx, font, name, {r.x + ctx.style.padding, y}, ctx.style.colors[.TEXT])
	if topic != "" {
		x := r.x + ctx.style.padding + ctx.text_width(font, name) + 12
		mu.draw_text(ctx, font, topic, {x, y}, theme.dim)
	}
	mu.pop_clip_rect(ctx)
}
