package main

import "core:strings"

// The marks the screen is drawn with. Most terminals draw emoji and the symbols
// around them, but the classic Windows console has fonts without them (and no
// fallback), so there each would be a box. Windows gets marks of the old OEM code
// page, which those fonts cover, unless the terminal is a modern one.

Icons :: struct {
	file:      string, // an attachment
	pin:       string, // a pinned message
	call:      string, // a call
	reply:     string, // a message that is a reply
	thread:    string, // a message that has a thread
	edit:      string, // a message being edited
	close:     string, // the button that closes a thread
	ok:        string, // a file that was saved
	fail:      string, // a file that could not be saved
	down:      string, // a file being saved
	unread:    string, // a channel with news
	arrow_l:   string, // the arrows around a value that is chosen
	arrow_r:   string,
	quote_bar: string, // in front of a quoted line
	role:      string, // after the name of an owner or admin
	levels:    [8]string, // a microphone level, from quiet to loud
}

ICONS_EMOJI :: Icons {
	file      = "📎",
	pin       = "📌",
	call      = "📞",
	reply     = "↪",
	thread    = "↩",
	edit      = "✎",
	close     = "✕",
	ok        = "✔",
	fail      = "✘",
	down      = "⇩",
	unread    = "◆",
	arrow_l   = "◂",
	arrow_r   = "▸",
	quote_bar = "▎",
	role      = "★",
	levels    = {"▁", "▂", "▃", "▄", "▅", "▆", "▇", "█"},
}

ICONS_PLAIN :: Icons {
	file      = "■",
	pin       = "▲",
	call      = "♫",
	reply     = "«",
	thread    = "»",
	edit      = "~",
	close     = "×",
	ok        = "√",
	fail      = "×",
	down      = "↓",
	unread    = "♦",
	arrow_l   = "◄",
	arrow_r   = "►",
	quote_bar = "│",
	role      = "♦",
	levels    = {"_", "░", "░", "▒", "▒", "▓", "▓", "█"},
}

// icons are the marks in use. It is set once at the start (icons_for).
icons := ICONS_EMOJI when ODIN_OS != .Windows else ICONS_PLAIN

// Terminals on Windows that draw emoji, by what they put in the environment of
// what runs in them. TERM_PROGRAM is set by VS Code, WezTerm, mintty, Hyper and
// others.
@(private = "file")
MODERN_TERMINAL_VARS := [?]string {
	"WT_SESSION", // Windows Terminal
	"TERM_PROGRAM",
	"WEZTERM_EXECUTABLE",
	"ALACRITTY_LOG",
	"ALACRITTY_SOCKET",
	"KITTY_WINDOW_ID",
	"WARP_IS_LOCAL_SHELL_SESSION",
}

// icons_for says which marks to use. YAP_CLI_ICONS=emoji or plain decides it;
// otherwise it is the emoji everywhere but on Windows, where it is those only in
// a terminal known to draw them. `get` reads an environment variable ("" if
// there is none).
icons_for :: proc(get: proc(name: string) -> string) -> Icons {
	switch get("YAP_CLI_ICONS") {
	case "emoji":
		return ICONS_EMOJI
	case "plain":
		return ICONS_PLAIN
	}
	when ODIN_OS != .Windows {
		return ICONS_EMOJI
	} else {
		for name in MODERN_TERMINAL_VARS {
			if get(name) != "" {
				return ICONS_EMOJI
			}
		}
		return ICONS_PLAIN
	}
}

// cat joins strings in the context's allocator (an arena, for what is kept
// between frames), tcat in the temporary one (for what is drawn at once).
cat :: proc(parts: ..string) -> string {
	return strings.concatenate(parts)
}

tcat :: proc(parts: ..string) -> string {
	return strings.concatenate(parts, context.temp_allocator)
}
