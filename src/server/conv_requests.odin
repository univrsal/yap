package server

import "core:log"
import "core:slice"
import "core:strings"

import "common:proto"

// This file handles what clients ask about conversations and voice rooms (see
// src/common/proto/convs.odin) and what they are told about them.
//
// A connection is told about the conversations its account is a member of when
// it logs in (see directory.odin), and about each later change to them. For
// example, a channel subscribed to on one device appears on the account's other
// devices as well.
//
// A connection's voice room belongs to that connection alone, and it has none
// until it joins one. An account can be in a room on only one connection at a
// time: joining on a second connection removes the first one from its room and
// tells it.
//
// A DM is opened with DM_Open, which creates it the first time. The account that
// opened it is told about it immediately, while the other account is told when
// the first message is posted (see messages.odin). This way a DM that was opened
// but left empty doesn't show up on the other side. A group is opened the same
// way with Group_Open.

// conv_request handles a request about conversations or rooms. It returns false
// if `op` isn't one.
conv_request :: proc(s: ^Server, u: ^Conn, id: u32, op: proto.Request_Op, body: []u8) -> bool {
	#partial switch op {
	case .Conv_Create:
		conv_create(s, u, id, body)
	case .Conv_Update:
		conv_update_request(s, u, id, body)
	case .Conv_Delete:
		conv_delete(s, u, id, body)
	case .Conv_Member_Set:
		conv_member_set(s, u, id, body)
	case .Conv_Admin_Set:
		conv_admin_set(s, u, id, body)
	case .Conv_Browse:
		conv_browse(s, u, id, body)
	case .Conv_Subscribe:
		conv_subscribe(s, u, id, body)
	case .Conv_Members:
		conv_members(s, u, id, body)
	case .Voice_Join:
		voice_join(s, u, id, body)
	case .Mark_Read:
		mark_read(s, u, id, body)
	case .Conv_Notify:
		conv_notify(s, u, id, body)
	case .DM_Open:
		dm_open(s, u, id, body)
	case .Group_Open:
		group_open(s, u, id, body)
	case .Conv_Rights_Get:
		conv_rights_get(s, u, id, body)
	case .Conv_Rights_Set:
		conv_rights_request(s, u, id, body)
	case:
		return false
	}
	return true
}

// send_conv tells a connection about a conversation as its account sees it,
// including what it may do there.
send_conv :: proc(s: ^Server, u: ^Conn, conv: ^Conv) {
	buf: [proto.CONV_MAX_SIZE]u8
	record := conv_record(&s.convs, conv, u.account.id)
	record.rights = conv_rights(conv, u.account)
	send_event(u, .Conv_Changed, proto.encode_conv(buf[:], record))
}

// send_read tells every connection of an account how far it has read in a
// conversation.
send_read :: proc(s: ^Server, acc: ^Account, conv: ^Conv) {
	buf: [proto.READ_CHANGED_SIZE]u8
	body := proto.encode_read_changed(&buf, conv_read_state(&s.convs, conv, acc.id))
	for u in acc.conns {
		send_event(u, .Read_Changed, body)
	}
}

// send_convs tells a connection about every conversation its account is told
// about (see conv_shown), in the order they appear in a list.
send_convs :: proc(s: ^Server, u: ^Conn) {
	for conv in convs_sorted(&s.convs) {
		if conv_shown(conv, u.account) {
			send_conv(s, u, conv)
		}
	}
}

// send_conv_to_account tells every connection of an account about a conversation,
// unless it may not see it.
send_conv_to_account :: proc(s: ^Server, account: proto.Account_Id, conv: ^Conv) {
	if acc := account_by_id(&s.accounts, account); acc != nil && conv_visible(conv, acc) {
		for u in acc.conns {
			send_conv(s, u, conv)
		}
	}
}

// dm_open answers with the DM between the connection's account and another
// account, creating it if it doesn't exist yet, since anyone may message anyone.
// The other account may be the connection's own, for a DM with oneself.
// The account's connections are told about the DM before the answer is sent, so
// they already know about it by the time the answer arrives.
@(private = "file")
dm_open :: proc(s: ^Server, u: ^Conn, id: u32, body: []u8) {
	other, ok := proto.decode_account_id(body)
	me := u.account.id
	switch {
	case !ok:
		respond(u, id, .Invalid)
		return
	case account_live(&s.accounts, other) == nil:
		respond(u, id, .Not_Found)
		return
	}
	conv := dm_find(&s.convs, me, other)
	if conv == nil {
		conv = dm_add(&s.convs, me, other, me)
		if conv == nil {
			respond(u, id, .Internal)
			return
		}
		log.debugf("%s opened a DM with account %d", conn_label(u), other)
	}
	// A DM that the other account opened and that has no messages yet is
	// new to this account, just like a DM that was created right now.
	send_conv_to_account(s, me, conv)
	buf: [4]u8
	respond(u, id, .Ok, proto.encode_conv_id(&buf, conv.id))
}

// How many groups an account may have started (that is, be `created_by`):
// without a message in them, and in all.
MAX_EMPTY_GROUPS :: 16
MAX_GROUPS_STARTED :: 1000

// groups_started counts the groups that `by` started, and how many of them
// have no messages.
groups_started :: proc(c: ^Convs, by: proto.Account_Id) -> (empty, total: int) {
	for _, conv in c.by_id {
		if conv.kind == .Group && conv.created_by == by {
			total += 1
			if conv.last_msg == 0 {
				empty += 1
			}
		}
	}
	return
}

// group_open answers with the group of the connection's account and the
// accounts it names, creating it if it doesn't exist yet, like dm_open does for
// a DM. Bots can't be in a group, neither as the one who opens it nor as one of
// the others.
@(private = "file")
group_open :: proc(s: ^Server, u: ^Conn, id: u32, body: []u8) {
	buf: [proto.MAX_GROUP_MEMBERS - 1]proto.Account_Id
	others, ok := proto.decode_group_open(body, &buf)
	me := u.account.id
	if !ok || slice.contains(others, me) {
		respond(u, id, .Invalid)
		return
	}
	if .Bot in u.account.flags {
		respond(u, id, .Denied)
		return
	}
	for other in others {
		acc := account_live(&s.accounts, other)
		if acc == nil {
			respond(u, id, .Not_Found)
			return
		}
		if .Bot in acc.flags {
			respond(u, id, .Denied)
			return
		}
	}
	accounts := make([]proto.Account_Id, len(others) + 1, context.temp_allocator)
	copy(accounts, others)
	accounts[len(others)] = me
	conv := group_find(&s.convs, accounts)
	if conv == nil {
		// A group is kept for good, and every pass over the conversations
		// (logging in, a change of roles) takes them all, so what one account
		// may start is limited: how many that nobody has written in yet, and
		// how many in all.
		empty, total := groups_started(&s.convs, me)
		if empty >= MAX_EMPTY_GROUPS || total >= MAX_GROUPS_STARTED {
			respond(u, id, .Too_Large)
			return
		}
		conv = group_add(&s.convs, accounts, me)
		if conv == nil {
			respond(u, id, .Internal)
			return
		}
		log.debugf("%s opened a group with %v", conn_label(u), others)
	}
	// As with a DM, a group that someone else opened and that has no messages
	// yet is new to this account.
	send_conv_to_account(s, me, conv)
	out: [4]u8
	respond(u, id, .Ok, proto.encode_conv_id(&out, conv.id))
}

@(private = "file")
conv_create :: proc(s: ^Server, u: ^Conn, id: u32, body: []u8) {
	raw_name, raw_topic, flags, ok := proto.decode_conv_create(body)
	private := .Private in flags
	name_buf: [proto.MAX_CHANNEL_NAME_SIZE]u8
	topic_buf: [proto.MAX_TOPIC_SIZE]u8
	name := proto.sanitize_text(raw_name, name_buf[:])
	topic := proto.sanitize_text(raw_topic, topic_buf[:])
	switch {
	case !can(u.account, .Create_Channels):
		respond(u, id, .Denied)
		return
	case !ok || name == "" || !channel_flags_ok(flags):
		respond(u, id, .Invalid)
		return
	case conv_by_name(&s.convs, name) != nil:
		respond(u, id, .Conflict)
		return
	case channel_count(&s.convs) >= proto.MAX_CHANNELS:
		respond(u, id, .Too_Large)
		return
	}
	// Place the new channel after all existing ones.
	position := 0
	for _, other in s.convs.by_id {
		position = max(position, other.position + 1)
	}
	conv := conv_add(&s.convs, name, topic, flags, u.account.id, position)
	// The creator of a channel is always a member of it, and its first admin.
	if conv == nil ||
	   !conv_member_add(&s.convs, conv, u.account.id) ||
	   !conv_set_admin(&s.convs, conv, u.account.id, true) {
		respond(u, id, .Internal)
		return
	}
	log.infof(
		"%s created the %s%s%schannel %q",
		conn_label(u),
		"private " if private else "",
		"default " if .Default in flags else "",
		"text-only " if .Text_Only in flags else "",
		conv.name,
	)
	buf: [4]u8
	respond(u, id, .Ok, proto.encode_conv_id(&buf, conv.id))
	for other in u.account.conns {
		send_conv(s, other, conv)
	}
}

// channel_flags_ok says whether a channel may have these flags: new accounts
// are only put in a Default channel that anyone could join, so it can't be
// private, and the home channel is more than that already.
@(private = "file")
channel_flags_ok :: proc(flags: proto.Conv_Flags) -> bool {
	return .Default not_in flags || flags & {.Private, .Home} == {}
}

@(private = "file")
// conv_browse answers with a page of the channels that the connection's account
// could subscribe to. These are the channels it isn't in but can see, and whose
// name or topic contains the query (ignoring case). With BROWSE_ALL, which is for
// managing channels, they are all the channels it may manage instead (see
// conv_manageable). The channels are kept in memory, so this loops over all of
// them, however far into the list the page is.
conv_browse :: proc(s: ^Server, u: ^Conn, id: u32, body: []u8) {
	b, ok := proto.decode_conv_browse(body)
	if !ok {
		respond(u, id, .Invalid)
		return
	}
	all := b.flags & proto.BROWSE_ALL != 0
	if all && !can(u.account, .Manage_Channels) {
		respond(u, id, .Denied)
		return
	}
	query := strings.to_lower(b.query, context.temp_allocator)
	records := make([dynamic]proto.Conv, 0, b.limit, context.temp_allocator)
	matched := 0
	more := false
	for conv in convs_sorted(&s.convs) {
		if all {
			if !conv_manageable(conv, u.account) {
				continue
			}
		} else if conv.kind != .Channel ||
		   !conv_visible(conv, u.account) ||
		   conv_is_member(conv, u.account.id) {
			continue
		}
		if query != "" &&
		   !strings.contains(strings.to_lower(conv.name, context.temp_allocator), query) &&
		   !strings.contains(strings.to_lower(conv.topic, context.temp_allocator), query) {
			continue
		}
		matched += 1
		if matched <= b.offset {
			continue
		}
		if len(records) == b.limit {
			more = true
			break
		}
		append(&records, conv_record(&s.convs, conv, u.account.id))
	}
	out := make([]u8, 1 + 2 + len(records) * proto.CONV_MAX_SIZE, context.temp_allocator)
	respond(u, id, .Ok, proto.encode_browse_page(out, more, records[:]))
}

@(private = "file")
conv_subscribe :: proc(s: ^Server, u: ^Conn, id: u32, body: []u8) {
	conv_id, on, ok := proto.decode_conv_subscribe(body)
	if !ok {
		respond(u, id, .Invalid)
		return
	}
	acc := u.account
	conv := conv_by_id(&s.convs, conv_id)
	// Those who manage channels may join a private channel they aren't in.
	rejoin := on && can(acc, .Manage_Channels) && conv != nil && conv_manageable(conv, acc)
	if conv == nil || conv.kind != .Channel || !(conv_visible(conv, acc) || rejoin) {
		respond(u, id, .Not_Found)
		return
	}
	if on {
		if !conv_is_member(conv, acc.id) {
			// Said before joining, so that it is among what the new member
			// has read already, like everything else in the channel.
			if .Home not_in conv.flags {
				system_post(s, conv, acc.id, .Joined)
			}
			if !conv_member_add(&s.convs, conv, acc.id) {
				respond(u, id, .Internal)
				return
			}
			log.infof("%s subscribed to %q", conn_label(u), conv.name)
			for other in acc.conns {
				send_conv(s, other, conv)
			}
		}
		respond(u, id, .Ok)
		return
	}

	switch {
	case .Home in conv.flags:
		// Everyone is in it, and stays in it.
		respond(u, id, .Denied)
		return
	case conv_is_member(conv, acc.id):
		if !conv_member_remove(&s.convs, conv, acc.id) {
			respond(u, id, .Internal)
			return
		}
		log.infof("%s unsubscribed from %q", conn_label(u), conv.name)
		member_gone(s, conv, acc.id)
		system_post(s, conv, acc.id, .Left)
	}
	respond(u, id, .Ok)
}

@(private = "file")
conv_members :: proc(s: ^Server, u: ^Conn, id: u32, body: []u8) {
	conv_id, ok := proto.decode_conv_id(body)
	if !ok {
		respond(u, id, .Invalid)
		return
	}
	conv := conv_by_id(&s.convs, conv_id)
	if conv == nil || (!conv_visible(conv, u.account) && !conv_manageable(conv, u.account)) {
		respond(u, id, .Not_Found)
		return
	}
	admins := conv_admins(conv)
	out := make([]u8, 2 + len(conv.members) * 4 + 2 + len(admins) * 4, context.temp_allocator)
	respond(u, id, .Ok, proto.encode_conv_members(out, conv.members[:], admins))
}

// voice_join puts a connection in a channel's voice room, or takes it out of its
// current room if the room is 0. Anyone who has Voice in the channel may be in
// its room, whether or not they are subscribed to the channel. A text-only
// channel has no room.
@(private = "file")
voice_join :: proc(s: ^Server, u: ^Conn, id: u32, body: []u8) {
	room, ok := proto.decode_room(body)
	if !ok {
		respond(u, id, .Invalid)
		return
	}
	if room != 0 {
		// Bots can't use voice (see proto/bots.odin).
		if .Bot in u.account.flags {
			respond(u, id, .Denied)
			return
		}
		conv := conv_by_id(&s.convs, proto.Conv_Id(room))
		if conv == nil || conv.kind != .Channel || !conv_visible(conv, u.account) {
			respond(u, id, .Not_Found)
			return
		}
		// Not in a text-only channel, nor without the right to talk there.
		if .Voice not_in conv_rights(conv, u.account) {
			respond(u, id, .Denied)
			return
		}
		// Only one connection of an account can be in a room at a time, so
		// any other connection that was in a room is removed from it and
		// told which room its account moved to.
		for other in u.account.conns {
			if other != u && other.room != 0 {
				conn_set_room(s, other, 0)
				buf: [4]u8
				send_event(other, .Voice_Moved, proto.encode_room(&buf, room))
			}
		}
	}
	conn_set_room(s, u, room)
	respond(u, id, .Ok)
}

// conn_set_room moves a connection to a voice room and makes the change visible
// to everyone. A camera that is on stays on in the new room only if that room
// has room for it (camera_allowed), and a camera or a shared screen only with
// Video there.
conn_set_room :: proc(s: ^Server, u: ^Conn, room: proto.Room) {
	if u.room == room {
		return
	}
	// Anywhere else it goes, it goes by the rights again.
	u.guest_room = 0
	// Leaving a call's room ends the call (see calls.odin).
	calls_room_left(s, u, room)
	if proto.room_call(room) != 0 {
		log.infof("%s is in call %d", conn_label(u), proto.room_call(room))
	} else if conv := conv_by_id(&s.convs, proto.Conv_Id(room)); conv != nil {
		log.infof("%s joined the voice of %q", conn_label(u), conv.name)
	} else {
		log.infof("%s left voice", conn_label(u))
	}
	u.room = room
	if .Camera in u.flags && !camera_allowed(s, u) {
		u.flags -= {.Camera}
	}
	if .Sharing in u.flags && room != 0 && !room_right(s, u, .Video) {
		u.flags -= {.Sharing}
	}
	bump_version(s)
}

// member_conv returns the conversation `conv_id` if the connection's account is a
// member of it, and otherwise the status explaining why not.
@(private = "file")
member_conv :: proc(s: ^Server, u: ^Conn, conv_id: proto.Conv_Id) -> (^Conv, proto.Status) {
	conv := conv_by_id(&s.convs, conv_id)
	if conv == nil || !conv_visible(conv, u.account) {
		return nil, .Not_Found
	}
	if !conv_is_member(conv, u.account.id) {
		return nil, .Denied
	}
	return conv, .Ok
}

// mark_read records that the account has read a conversation up to a message.
// The read position only ever moves forward. Every connection of the account is
// told about it so that the others stop showing the conversation as unread.
@(private = "file")
mark_read :: proc(s: ^Server, u: ^Conn, id: u32, body: []u8) {
	conv_id, msg, ok := proto.decode_mark_read(body)
	if !ok {
		respond(u, id, .Invalid)
		return
	}
	conv, status := member_conv(s, u, conv_id)
	if conv == nil {
		respond(u, id, status)
		return
	}
	respond(u, id, .Ok)
	if conv_set_read(&s.convs, conv, u.account.id, msg) {
		send_read(s, u.account, conv)
	}
}

// conv_notify sets how much notification a conversation may cause for the account.
@(private = "file")
conv_notify :: proc(s: ^Server, u: ^Conn, id: u32, body: []u8) {
	conv_id, notify, ok := proto.decode_conv_notify(body)
	if !ok {
		respond(u, id, .Invalid)
		return
	}
	conv, status := member_conv(s, u, conv_id)
	if conv == nil {
		respond(u, id, status)
		return
	}
	if !conv_set_notify(&s.convs, conv, u.account.id, notify) {
		respond(u, id, .Internal)
		return
	}
	respond(u, id, .Ok)
	for other in u.account.conns {
		send_conv(s, other, conv)
	}
}

// Managing channels (phase 13): renaming a channel and changing its topic
// (Manage_Channels or being its admin) and its position in the lists
// (Manage_Channels), archiving a channel, which is as good as deleting it (also
// Manage_Channels), adding somebody to a channel, which is as if they had
// subscribed (requires Invite and being in it, or being its admin), removing
// somebody from a private channel (Manage_Channels or being its admin), and who
// its admins are (conv_admin_set). Those who manage channels may do this to the
// private channels they aren't in as well (conv_manageable), which they find
// with Conv_Browse's BROWSE_ALL.
//
// The voice room of a private channel is only for its members. Whoever is
// removed from the channel or leaves it is removed from its room as well, and
// nobody else is told who is in the room (see sync_state).

@(private = "file")
conv_update_request :: proc(s: ^Server, u: ^Conn, id: u32, body: []u8) {
	up, ok := proto.decode_conv_update(body)
	conv := conv_by_id(&s.convs, up.conv)
	// A channel's admin may change its name and topic and whether it is
	// private, and nothing else.
	admin := conv != nil && conv_admin(conv, u.account.id) && conv_visible(conv, u.account)
	admin_only :=
		up.mask &
			~u8(proto.CONV_UPDATE_NAME | proto.CONV_UPDATE_TOPIC | proto.CONV_UPDATE_PRIVATE) ==
		0
	switch {
	case !ok:
		respond(u, id, .Invalid)
		return
	case !can(u.account, .Manage_Channels) && !(admin && admin_only):
		respond(u, id, .Denied)
		return
	case conv == nil || (!admin && !conv_manageable(conv, u.account)):
		respond(u, id, .Not_Found)
		return
	}
	name, topic, position := conv.name, conv.topic, conv.position
	name_buf: [proto.MAX_CHANNEL_NAME_SIZE]u8
	topic_buf: [proto.MAX_TOPIC_SIZE]u8
	if up.mask & proto.CONV_UPDATE_NAME != 0 {
		name = proto.sanitize_text(up.name, name_buf[:])
		if name == "" {
			respond(u, id, .Invalid)
			return
		}
		if other := conv_by_name(&s.convs, name); other != nil && other != conv {
			respond(u, id, .Conflict)
			return
		}
	}
	if up.mask & proto.CONV_UPDATE_TOPIC != 0 {
		topic = proto.sanitize_text(up.topic, topic_buf[:])
	}
	if up.mask & proto.CONV_UPDATE_POSITION != 0 {
		position = up.position
	}
	flags := conv.flags
	if up.mask & proto.CONV_UPDATE_PRIVATE != 0 {
		if up.private && .Home in conv.flags {
			respond(u, id, .Invalid)
			return
		}
		flags = flags + {.Private} if up.private else flags - {.Private}
	}
	if up.mask & proto.CONV_UPDATE_FLAGS != 0 {
		flags = flags - proto.CONV_SETTABLE_FLAGS + up.flags
	}
	// A private channel can't be a default one (see channel_flags_ok).
	if !channel_flags_ok(flags) {
		respond(u, id, .Invalid)
		return
	}
	was_private := .Private in conv.flags
	// The old name and topic, for the system messages about the change.
	old_name := strings.clone(conv.name, context.temp_allocator)
	old_topic := strings.clone(conv.topic, context.temp_allocator)
	if !conv_update(&s.convs, conv, name, topic, position) ||
	   (flags != conv.flags && !conv_set_flags(&s.convs, conv, flags)) {
		respond(u, id, .Internal)
		return
	}
	log.infof("%s changed the channel %q", conn_label(u), conv.name)
	respond(u, id, .Ok)
	if conv.name != old_name {
		system_post(s, conv, u.account.id, .Renamed, 0, system_change_text(old_name, conv.name))
	}
	if conv.topic != old_topic {
		system_post(
			s,
			conv,
			u.account.id,
			.Topic_Changed,
			0,
			system_change_text(old_topic, conv.topic),
		)
	}
	if (.Private in conv.flags) != was_private {
		system_post(s, conv, u.account.id, .Made_Private if .Private in conv.flags else .Made_Public)
	}
	// This also empties the voice room of a channel that became text only or
	// private.
	channel_access_changed(s, conv)
}

@(private = "file")
conv_delete :: proc(s: ^Server, u: ^Conn, id: u32, body: []u8) {
	conv_id, ok := proto.decode_conv_id(body)
	conv := conv_by_id(&s.convs, conv_id)
	switch {
	case !can(u.account, .Manage_Channels):
		respond(u, id, .Denied)
		return
	case !ok:
		respond(u, id, .Invalid)
		return
	case conv == nil || !conv_manageable(conv, u.account):
		respond(u, id, .Not_Found)
		return
	case .Home in conv.flags:
		respond(u, id, .Invalid)
		return
	}
	// Said while the members still have the channel, before it is archived.
	system_post(s, conv, u.account.id, .Archived)
	if !conv_set_flags(&s.convs, conv, conv.flags + {.Archived}) {
		respond(u, id, .Internal)
		return
	}
	log.infof("%s archived the channel %q", conn_label(u), conv.name)
	respond(u, id, .Ok)
	buf: [4]u8
	gone := proto.encode_conv_id(&buf, conv.id)
	for m in conv.members {
		if acc := account_by_id(&s.accounts, m); acc != nil {
			for other in acc.conns {
				send_event(other, .Conv_Removed, gone)
			}
		}
	}
	room_check(s, conv)
}

@(private = "file")
conv_member_set :: proc(s: ^Server, u: ^Conn, id: u32, body: []u8) {
	conv_id, account, on, ok := proto.decode_conv_member_set(body)
	if !ok {
		respond(u, id, .Invalid)
		return
	}
	conv := conv_by_id(&s.convs, conv_id)
	target := account_live(&s.accounts, account)
	switch {
	// Those who manage channels may remove members from a private channel they
	// aren't in, but adding someone requires being in it.
	case conv == nil ||
	     conv.kind != .Channel ||
	     (!conv_visible(conv, u.account) && (on || !conv_manageable(conv, u.account))):
		respond(u, id, .Not_Found)
		return
	case on &&
	     !(can(u.account, .Invite) && conv_is_member(conv, u.account.id)) &&
	     !conv_admin(conv, u.account.id):
		respond(u, id, .Denied)
		return
	case !on && !can(u.account, .Manage_Channels) && !conv_admin(conv, u.account.id):
		respond(u, id, .Denied)
		return
	case target == nil:
		respond(u, id, .Not_Found)
		return
	case on && .See not_in conv_role_rights(conv, target):
		// Nobody is added to a channel they wouldn't see.
		respond(u, id, .Denied)
		return
	case !on && (.Private not_in conv.flags || .Home in conv.flags):
		// Removing someone from a public channel makes no sense, since they
		// could just subscribe again.
		respond(u, id, .Invalid)
		return
	case !on && target != u.account && !outranks(u.account, permissions(target)):
		// Someone can't remove a member from a private channel if that member
		// has more permissions.
		respond(u, id, .Denied)
		return
	}
	if on {
		if !conv_is_member(conv, account) {
			// Everything already in the channel counts as read for a newly added
			// member, including that they were added.
			system_post(s, conv, u.account.id, .Added, account)
			if !conv_member_add(&s.convs, conv, account) {
				respond(u, id, .Internal)
				return
			}
			log.infof("%s added %s to %q", conn_label(u), target.username, conv.name)
			send_conv_to_account(s, account, conv)
			if .Private in conv.flags {
				bump_version(s) // the new member can now see who is in the room
			}
		}
		respond(u, id, .Ok)
		return
	}
	if conv_is_member(conv, account) {
		if !conv_member_remove(&s.convs, conv, account) {
			respond(u, id, .Internal)
			return
		}
		log.infof("%s took %s out of %q", conn_label(u), target.username, conv.name)
		member_gone(s, conv, account)
		system_post(s, conv, u.account.id, .Removed, account)
	}
	respond(u, id, .Ok)
}

// conv_admin_set makes a member of a channel one of its admins, or no longer
// one. Its admins may make others admins and stop being one themselves; those
// with Manage_Channels may also make an admin no longer one. The member is
// sent the channel again, which says whether it is an admin now.
@(private = "file")
conv_admin_set :: proc(s: ^Server, u: ^Conn, id: u32, body: []u8) {
	conv_id, account, on, ok := proto.decode_conv_member_set(body)
	if !ok {
		respond(u, id, .Invalid)
		return
	}
	conv := conv_by_id(&s.convs, conv_id)
	target := account_live(&s.accounts, account)
	managing := conv != nil && can(u.account, .Manage_Channels) && conv_manageable(conv, u.account)
	admin := conv != nil && conv_admin(conv, u.account.id)
	switch {
	case conv == nil || conv.kind != .Channel || (!conv_visible(conv, u.account) && !managing):
		respond(u, id, .Not_Found)
		return
	case !managing && !admin:
		respond(u, id, .Denied)
		return
	case !on && account != u.account.id && !managing:
		// An admin may only stop being one themselves.
		respond(u, id, .Denied)
		return
	case target == nil || !conv_is_member(conv, account):
		respond(u, id, .Not_Found)
		return
	}
	if on != conv_admin(conv, account) {
		if !conv_set_admin(&s.convs, conv, account, on) {
			respond(u, id, .Internal)
			return
		}
		log.infof(
			"%s made %s %s of %q",
			conn_label(u),
			target.username,
			"an admin" if on else "no longer an admin",
			conv.name,
		)
		send_conv_to_account(s, account, conv)
	}
	respond(u, id, .Ok)
}

// member_gone tells an account's connections that they are no longer part of a
// conversation, and removes them from its voice room if they may no longer be
// in it.
member_gone :: proc(s: ^Server, conv: ^Conv, account: proto.Account_Id) {
	buf: [4]u8
	gone := proto.encode_conv_id(&buf, conv.id)
	if acc := account_by_id(&s.accounts, account); acc != nil {
		for other in acc.conns {
			send_event(other, .Conv_Removed, gone)
		}
	}
	room_check(s, conv)
}

// room_check removes everyone who may no longer talk in a channel's voice room
// (it is text only, or they lost Voice or See there) from that room and tells
// them with a Voice_Moved event to no room, and turns off the cameras and
// screens of those who stay without Video. Those a moderator moved there stay
// whatever their rights (moderation.odin), as long as the room is still there.
room_check :: proc(s: ^Server, conv: ^Conv) {
	changed := .Private in conv.flags
	gone := conv.flags & {.Archived, .Text_Only} != {}
	for _, other in s.conns {
		if other.account == nil || other.room != proto.Room(conv.id) {
			continue
		}
		if (other.guest_room == other.room && !gone) ||
		   .Voice in conv_rights(conv, other.account) {
			// Still there, but perhaps no longer with a camera or a screen.
			if other.flags & {.Camera, .Sharing} != {} && !room_right(s, other, .Video) {
				other.flags -= {.Camera, .Sharing}
				changed = true
			}
			continue
		}
		conn_set_room(s, other, 0)
		buf: [4]u8
		send_event(other, .Voice_Moved, proto.encode_room(&buf, 0))
		changed = true
	}
	if changed {
		bump_version(s)
	}
}

// room_right returns whether a connection may use `right` (Speak or Video) in
// the voice room it is in. Both of a call may do both. Someone a moderator
// moved to a room may speak there whatever their rights, but like everyone
// else needs Video for their camera or screen.
room_right :: proc(s: ^Server, u: ^Conn, right: proto.Conv_Right) -> bool {
	if u.room == 0 {
		return false
	}
	if proto.room_call(u.room) != 0 || (right == .Speak && u.guest_room == u.room) {
		return true
	}
	conv := conv_by_id(&s.convs, proto.Conv_Id(u.room))
	return conv != nil && right in conv_rights(conv, u.account)
}

// room_hidden returns whether an account isn't allowed to know who is in a room.
// This is the case for the room of a channel it may not see, such as a private
// one it isn't in, unless a moderator moved it there and it hasn't left
// (moderation.odin).
room_hidden :: proc(s: ^Server, room: proto.Room, account: proto.Account_Id) -> bool {
	if room == 0 {
		return false
	}
	if proto.room_call(room) != 0 {
		return !call_room_member(s, room, account)
	}
	conv := conv_by_id(&s.convs, proto.Conv_Id(room))
	if conv == nil {
		return false
	}
	acc := account_by_id(&s.accounts, account)
	if acc != nil {
		for u in acc.conns {
			if u.guest_room == room {
				return false
			}
		}
	}
	return !conv_visible(conv, acc)
}

// Rights in channels (proto.Conv_Right): what each role may do in a channel is
// its rights map, which those with Manage_Channels read and replace whole.

// conv_rights_get answers with a channel's rights map, in the order of the
// roles' ids.
@(private = "file")
conv_rights_get :: proc(s: ^Server, u: ^Conn, id: u32, body: []u8) {
	conv_id, ok := proto.decode_conv_id(body)
	conv := conv_by_id(&s.convs, conv_id)
	switch {
	case !can(u.account, .Manage_Channels):
		respond(u, id, .Denied)
		return
	case !ok:
		respond(u, id, .Invalid)
		return
	case conv == nil || !conv_manageable(conv, u.account):
		respond(u, id, .Not_Found)
		return
	}
	entries := make([dynamic]proto.Role_Rights, 0, len(conv.rights), context.temp_allocator)
	for role, rights in conv.rights {
		append(&entries, proto.Role_Rights{role, rights})
	}
	slice.sort_by(entries[:], proc(a, b: proto.Role_Rights) -> bool {return a.role < b.role})
	buf: [proto.RIGHTS_MAP_MAX_SIZE]u8
	respond(u, id, .Ok, proto.encode_rights_map(buf[:], entries[:]))
}

// conv_rights_request replaces a channel's rights map. Every role in it must
// exist and appear once. In the home channel, which everyone is in, everyone
// must keep See.
@(private = "file")
conv_rights_request :: proc(s: ^Server, u: ^Conn, id: u32, body: []u8) {
	buf: [proto.MAX_ROLES]proto.Role_Rights
	conv_id, entries, ok := proto.decode_conv_rights_set(body, buf[:])
	conv := conv_by_id(&s.convs, conv_id)
	switch {
	case !can(u.account, .Manage_Channels):
		respond(u, id, .Denied)
		return
	case !ok:
		respond(u, id, .Invalid)
		return
	case conv == nil || !conv_manageable(conv, u.account):
		respond(u, id, .Not_Found)
		return
	}
	everyone_sees := false
	for e, i in entries {
		if e.role not_in s.accounts.roles {
			respond(u, id, .Invalid)
			return
		}
		for other in entries[:i] {
			if other.role == e.role {
				respond(u, id, .Invalid)
				return
			}
		}
		if e.role == proto.EVERYONE_ROLE && .See in e.rights {
			everyone_sees = true
		}
	}
	if .Home in conv.flags && !everyone_sees {
		respond(u, id, .Invalid)
		return
	}
	if !conv_rights_set(&s.convs, conv, entries) {
		respond(u, id, .Internal)
		return
	}
	log.infof("%s changed the rights in %q", conn_label(u), conv.name)
	respond(u, id, .Ok)
	channel_access_changed(s, conv)
}

// channel_access_changed tells the members of a channel, or of every channel if
// `conv` is nil, what they may now do there, after something that decides it
// changed: a rights map, a channel's flags, or roles. A member who may no longer
// see it is told it is gone (it stays a member, see conv_reader), and one who
// may see it again is told about it again. Whoever may no longer talk there
// leaves its voice room, and everyone's view of who is in which room is
// brought up to date.
channel_access_changed :: proc(s: ^Server, conv: ^Conv = nil) {
	buf: [4]u8
	for c in convs_sorted(&s.convs) {
		if c.kind != .Channel || .Archived in c.flags || (conv != nil && c != conv) {
			continue
		}
		gone := proto.encode_conv_id(&buf, c.id)
		for m in c.members {
			acc := account_by_id(&s.accounts, m)
			if acc == nil {
				continue
			}
			if conv_visible(c, acc) {
				for u in acc.conns {
					send_conv(s, u, c)
				}
			} else {
				for u in acc.conns {
					send_event(u, .Conv_Removed, gone)
				}
			}
		}
		room_check(s, c)
	}
	bump_version(s)
}
