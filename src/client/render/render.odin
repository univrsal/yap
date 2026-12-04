package render

import glfw "client:wglfw"
import "core:math"
import "core:time"
import "core:unicode/utf8"
import mu "vendor:microui"
import "client:prof"

// Draws microui's command list. Rects and text are quads from the font atlas
// (font.odin), which is rasterized at the display's density so they stay sharp
// on high-DPI screens. microui's own icons come from its built-in atlas. Quads
// are batched and flushed whenever the clip rect or the texture changes.
//
// How the quads are drawn is up to the GPU backend: Direct3D 11 on Windows
// (gpu_d3d11.odin), Metal on macOS (gpu_metal.odin) and OpenGL everywhere else
// (gpu_gl.odin). All of them provide the same gpu_* procs over the same
// vertices.
//
// Everything is laid out in logical pixels, and `scale` is the number of
// physical pixels per logical pixel.

MAX_QUADS :: 4096

Vertex :: struct {
	pos:   [2]f32,
	uv:    [2]f32,
	color: [4]u8,
}

// A texture as the backend knows it: an OpenGL texture name or a pointer to
// the backend's own record of a texture. 0 means no texture.
Gpu_Texture :: distinct uintptr

// The underlying device, for a library that creates textures that we draw
// (yap_video, see video/native.odin). This is Direct3D 11's
// ID3D11Device, Metal's MTLDevice together with the MTLCommandQueue that the
// frames go through, or, for OpenGL, glfwGetProcAddress to look up the
// current context's functions.
Gpu_Native :: struct {
	d3d11_device: rawptr,
	gl_get_proc:  rawptr,
	metal_device: rawptr,
	metal_queue:  rawptr,
}

// What a texture holds, which determines how it is drawn.
Texture_Kind :: enum {
	// Coverage for text and icons, one byte per pixel. It is drawn in the
	// quad's color and 1:1 with physical pixels, so without filtering.
	Alpha,
	// A picture in RGBA, usually drawn smaller than its original size, so
	// it is filtered.
	Rgba,
}

// Icon ids from here on mean "the picture at this index of the frame's draw
// list" (Renderer.images). microui's own icons never reach this range.
IMAGE_ICON_BASE :: 2000

// An icon command with this id is a border around its rect (draw_border).
BORDER_ICON :: mu.Icon(UI_ICON_BASE - 1)
// An icon command with this id is the filled area inside that border
// (draw_frame).
INSIDE_BORDER_ICON :: mu.Icon(UI_ICON_BASE - 2)

// An icon command with this id draws the shadow that a floating window with
// that rect casts (draw_shadow).
SHADOW_ICON :: mu.Icon(UI_ICON_BASE - 3)

// An icon command with this id fills the triangle in the top left half of its
// rect, from its top edge down to its bottom left corner (draw_slant).
SLANT_ICON :: mu.Icon(UI_ICON_BASE - 5)

// draw_slant fills the top left half of `rect`: its top edge, its left edge,
// and a slanted edge from the top right corner down to the bottom left one,
// smooth at any scale (microui only has rects).
draw_slant :: proc(ctx: ^mu.Context, rect: mu.Rect, color: mu.Color) {
	if rect.w > 0 && rect.h > 0 {
		mu.draw_icon(ctx, SLANT_ICON, rect, color)
	}
}

// draw_shadow draws the shadow under a window `rect` (see SHADOW_BLUR).
// Draw it before the window.
draw_shadow :: proc(ctx: ^mu.Context, rect: mu.Rect, color: mu.Color) {
	mu.draw_icon(ctx, SHADOW_ICON, rect, color)
}

// draw_border draws a one pixel border inside `rect` like mu.draw_box does,
// but as a single command so the renderer can snap it as a whole
// (push_border).
draw_border :: proc(ctx: ^mu.Context, rect: mu.Rect, color: mu.Color) {
	mu.draw_icon(ctx, BORDER_ICON, rect, color)
}

// How round the corners of controls (buttons, text boxes) and of the windows
// that float over the main window are, in logical pixels.
CONTROL_RADIUS :: 4
WINDOW_RADIUS :: 6

// Which corners of a rect are rounded.
Corner :: enum {
	Top_Left,
	Top_Right,
	Bottom_Left,
	Bottom_Right,
}
Corners :: bit_set[Corner]
ALL_CORNERS :: Corners{.Top_Left, .Top_Right, .Bottom_Left, .Bottom_Right}
TOP_CORNERS :: Corners{.Top_Left, .Top_Right}

// What a rounded rect command draws.
@(private)
Rounded_Shape :: enum {
	Fill, // the whole rect
	Border, // a border one line thick inside the rect, like draw_border
	// Fill and Border for the rect grown by one line on every side once it
	// is snapped, with its radius grown as much: a ring around a Border of
	// the same rect, touching it at any scale (draw_rounded_outside).
	Fill_Out,
	Border_Out,
}

// Icon commands with ids from here on are rounded rects (rounded_id), up to
// the ids of pictures.
@(private)
ROUNDED_ICON_BASE :: 300
@(private)
ROUNDED_ICONS :: len(Rounded_Shape) * 16 * (ROUND_MAX + 1)
#assert(UI_ICON_BASE + ICON_SLOTS <= ROUNDED_ICON_BASE)
#assert(ROUNDED_ICON_BASE + ROUNDED_ICONS <= IMAGE_ICON_BASE)

// rounded_id returns the icon id that draws a rounded rect.
@(private)
rounded_id :: proc(shape: Rounded_Shape, corners: Corners, radius: i32) -> mu.Icon {
	return mu.Icon(
		ROUNDED_ICON_BASE +
		(int(shape) * 16 + int(transmute(u8)corners)) * (ROUND_MAX + 1) +
		int(clamp(radius, 0, ROUND_MAX)),
	)
}

// rounded_of decodes an id from rounded_id.
@(private)
rounded_of :: proc(
	id: mu.Icon,
) -> (
	shape: Rounded_Shape,
	corners: Corners,
	radius: i32,
	ok: bool,
) {
	n := int(id) - ROUNDED_ICON_BASE
	if n < 0 || n >= ROUNDED_ICONS {
		return
	}
	radius = i32(n % (ROUND_MAX + 1))
	n /= ROUND_MAX + 1
	return Rounded_Shape(n / 16), transmute(Corners)u8(n % 16), radius, true
}

// draw_rounded fills `rect` with its `corners` rounded to `radius` logical
// pixels (at most ROUND_MAX, and at most half the rect's width and height).
draw_rounded :: proc(
	ctx: ^mu.Context,
	rect: mu.Rect,
	color: mu.Color,
	radius: i32,
	corners := ALL_CORNERS,
) {
	mu.draw_icon(ctx, rounded_id(.Fill, corners, radius), rect, color)
}

// draw_rounded_border is draw_border with rounded corners.
draw_rounded_border :: proc(
	ctx: ^mu.Context,
	rect: mu.Rect,
	color: mu.Color,
	radius: i32,
	corners := ALL_CORNERS,
) {
	mu.draw_icon(ctx, rounded_id(.Border, corners, radius), rect, color)
}

// draw_rounded_outside is draw_rounded (or with `border`,
// draw_rounded_border) for `rect` grown by one line (line_thickness) on
// every side, with `radius` grown as much. A rect grown by a logical pixel
// would be snapped on its own, a physical pixel or two further out depending
// on where it is at a fractional scale, so a line drawn around another would
// touch it on some sides and leave a gap on others.
draw_rounded_outside :: proc(
	ctx: ^mu.Context,
	rect: mu.Rect,
	color: mu.Color,
	radius: i32,
	border := false,
	corners := ALL_CORNERS,
) {
	// Two logical pixels covers the line and the rect's own rounding.
	draw_icon_reaching(
		ctx,
		rounded_id(.Border_Out if border else .Fill_Out, corners, radius),
		rect,
		mu.expand_rect(rect, 2),
		color,
	)
}

// draw_icon_reaching is mu.draw_icon for an icon command that draws past its
// `rect`, as far as `reach`. microui only clips a command whose rect isn't
// all inside the clip rect, so this clips by `reach` instead.
draw_icon_reaching :: proc(ctx: ^mu.Context, id: mu.Icon, rect, reach: mu.Rect, color: mu.Color) {
	clipped := mu.check_clip(ctx, reach)
	switch clipped {
	case .NONE:
	case .ALL:
		return
	case .PART:
		mu.set_clip(ctx, mu.get_clip_rect(ctx))
	}
	cmd := mu.push_command(ctx, mu.Command_Icon)
	cmd.id, cmd.rect, cmd.color = id, rect, color
	if clipped == .PART {
		mu.set_clip(ctx, mu.unclipped_rect)
	}
}

// draw_frame is microui's default_draw_frame, with its border drawn by
// draw_border. Set it as the context's draw_frame. With a border, the fill is
// snapped from the same box as the border and fills exactly the area inside
// it. If the fill were snapped on its own, it could leave a one pixel gap
// inside the border on some sides but not on others.
//
// Controls and panels get rounded corners, and so do the windows that float
// over the main window, with their title bars rounded at the top to match. The
// main window and the rail (whose zindex keeps them under everything) are the
// window's own surface and stay square.
draw_frame :: proc(ctx: ^mu.Context, rect: mu.Rect, colorid: mu.Color_Type) {
	radius, corners := frame_rounding(ctx, rect, colorid)
	if colorid == .TITLE_BG && radius > 0 && ctx.style.colors[.BORDER].a != 0 {
		// The title bar is filled out to the outer edge of the window's
		// border, and the border is drawn over it again. Filled only up to the
		// border's inner edge, the title bar's corners and the border would
		// each cover part of the pixels along that curve, and the window's
		// color would show through between them.
		cnt := mu.get_current_container(ctx)
		draw_rounded(ctx, mu.expand_rect(rect, 1), ctx.style.colors[.TITLE_BG], radius, corners)
		draw_rounded_border(ctx, mu.expand_rect(cnt.rect, 1), ctx.style.colors[.BORDER], radius)
		return
	}
	// Buttons are flat: filled, without a border.
	bordered :=
		colorid != .SCROLL_BASE &&
		colorid != .SCROLL_THUMB &&
		colorid != .TITLE_BG &&
		colorid != .BUTTON &&
		colorid != .BUTTON_HOVER &&
		colorid != .BUTTON_FOCUS &&
		ctx.style.colors[.BORDER].a != 0
	if !bordered {
		if radius > 0 {
			draw_rounded(ctx, rect, ctx.style.colors[colorid], radius, corners)
		} else {
			mu.draw_rect(ctx, rect, ctx.style.colors[colorid])
		}
		return
	}
	outer := mu.expand_rect(rect, 1)
	if radius > 0 {
		// The fill goes under the border, out to its rounded edge. If it only
		// went up to the border's inner edge, the two would each cover part of
		// the pixels along that curve, and what is behind would show through
		// there.
		if color := ctx.style.colors[colorid]; color.a != 0 {
			draw_rounded(ctx, outer, color, radius, corners)
		}
		draw_rounded_border(ctx, outer, ctx.style.colors[.BORDER], radius, corners)
		return
	}
	if color := ctx.style.colors[colorid]; color.a != 0 {
		mu.draw_icon(ctx, INSIDE_BORDER_ICON, outer, color)
	}
	draw_border(ctx, outer, ctx.style.colors[.BORDER])
}

// frame_rounding returns how a frame drawn with draw_frame is rounded.
@(private = "file")
frame_rounding :: proc(
	ctx: ^mu.Context,
	rect: mu.Rect,
	colorid: mu.Color_Type,
) -> (
	radius: i32,
	corners: Corners,
) {
	#partial switch colorid {
	case .BUTTON, .BUTTON_HOVER, .BUTTON_FOCUS, .BASE, .BASE_HOVER, .BASE_FOCUS:
		return CONTROL_RADIUS, ALL_CORNERS
	case .SCROLL_BASE, .SCROLL_THUMB:
		return min(rect.w, rect.h) / 2, ALL_CORNERS
	case .PANEL_BG:
		return WINDOW_RADIUS, ALL_CORNERS
	case .WINDOW_BG, .TITLE_BG:
		// A window's frame and title bar are drawn while it is the current
		// container (begin_window).
		if ctx.container_stack.idx == 0 || mu.get_current_container(ctx).zindex < 0 {
			return
		}
		return WINDOW_RADIUS, ALL_CORNERS if colorid == .WINDOW_BG else TOP_CORNERS
	}
	return
}

Image_Draw :: struct {
	texture: Gpu_Texture,
	// The part of the texture to draw (u0, v0, u1, v1), or all of it if
	// zero.
	uv:      [4]f32,
	// The image is drawn this many line thicknesses (push_border's) in from
	// its rect on every side, once that is snapped. This keeps a dot inside
	// a ring with the same rect in the middle at any scale.
	inset:   i32,
	// Or this many logical pixels out from it, rounded to whole physical
	// pixels, the same on every side. This keeps a ring around a picture
	// drawn in the same rect in the middle at any scale.
	grow:    i32,
}

// The fonts are the UI's and the chat's, which is the same font zoomed to the
// chat's size (font.odin). microui refers to a font by an opaque handle that
// identifies which of the two fonts and which face (Font_Style) is meant. nil
// is the UI's font in Regular (microui's default), CHAT_FONT is the chat's
// font, and chat_font gives any face of the chat's font.
Font_Kind :: enum {
	UI,
	Chat,
	// The UI's font blown up PREVIEW_ZOOM times, for looking at an emoji
	// closely (a hover preview). Its atlases are only created once it is
	// drawn with.
	Preview,
	// The UI's font LIST_ZOOM times bigger, for the channel list. Like the
	// preview's, its atlases are only created once it is drawn with.
	List,
	// The chat's font HEADING_ZOOM times bigger, for a message's headings of
	// level 1 to 3 (heading_font). Their atlases are only created once they
	// are drawn with too.
	Heading_1,
	Heading_2,
	Heading_3,
}

PREVIEW_ZOOM :: 3
LIST_ZOOM :: 1.15
HEADING_ZOOM := [3]f32{1.5, 1.3, 1.15}

// heading_font returns the font for a heading of `level` (1 to 6) in a text
// whose font is `font`, in `style`. Headings of level 4 and below, and those in
// a text that isn't in the chat's font, are as big as the text.
heading_font :: proc(font: mu.Font, level: int, style: Font_Style) -> mu.Font {
	if uintptr(font) & 0xf != uintptr(Font_Kind.Chat) || level < 1 || level > 3 {
		return font_with_style(font, style)
	}
	return font_handle(Font_Kind(int(Font_Kind.Heading_1) + level - 1), style)
}

// PREVIEW_FONT is the handle of the large font.
PREVIEW_FONT :: mu.Font(uintptr(Font_Kind.Preview))

// LIST_FONT is the handle of the channel list's font.
LIST_FONT :: mu.Font(uintptr(Font_Kind.List))

CHAT_FONT :: mu.Font(uintptr(1))

// font_handle returns the handle for the font of `kind` in `style`.
font_handle :: proc(kind: Font_Kind, style: Font_Style) -> mu.Font {
	return mu.Font(uintptr(kind) | uintptr(style) << 4)
}

// chat_font returns the handle for the chat's font in `style`.
chat_font :: proc(style: Font_Style) -> mu.Font {
	return font_handle(.Chat, style)
}

// font_with_style returns `font` (the UI's or the chat's) in another face.
font_with_style :: proc(font: mu.Font, style: Font_Style) -> mu.Font {
	return mu.Font(uintptr(font) &~ uintptr(0xf0) | uintptr(style) << 4)
}

// font_style returns the face that a handle refers to.
font_style :: proc(font: mu.Font) -> Font_Style {
	return Font_Style((uintptr(font) >> 4 & 0xf) % len(Font_Style))
}

Font_Slot :: struct {
	font:            Font,
	textures:        [Font_Style]Gpu_Texture, // the faces' atlases; 0 until drawn
	fallback_texture: Gpu_Texture, // the fallback glyphs' atlas (glyph_atlas.odin); 0 until it has glyphs
	emoji_texture:    Gpu_Texture, // the system's color emoji (Font.emoji); 0 until it has some
	// The requested zoom (font_set_zoom). The font applies it with its next
	// atlas.
	zoom:            f32,
}

Renderer :: struct {
	gpu:              Gpu,
	fonts:            [Font_Kind]Font_Slot,
	// The system's fonts, which every font falls back on (sysfont.odin).
	system:           System_Fonts,
	icon_texture:     Gpu_Texture, // microui's own icons
	icons:            Icon_Atlas, // our own icons (icons.odin)
	icons_texture:    Gpu_Texture,
	// The window's own controls (Minimize..Close) are drawn at the display's
	// density alone, without the UI's zoom on top. They have their own atlas
	// for `control_scale` physical pixels per logical pixel, which the client
	// sets before each frame (0 means the same as `scale`).
	control_scale:    f32,
	controls:         Icon_Atlas,
	controls_texture: Gpu_Texture,
	emoji_texture:    Gpu_Texture, // the emoji sheet (emoji_atlas.odin); 0 until it is decoded
	bound:            Gpu_Texture, // the texture used by the pending quads
	rgba:             bool, // the bound texture is a picture, not an atlas
	images:           ^[dynamic]Image_Draw, // this frame's pictures, filled in by the UI
	vertices:         [MAX_QUADS * 4]Vertex,
	quads:            int,
	scale:            f32,
	// The root container being drawn. `origin` is its position (logical),
	// which its commands are relative to, and `snapped` is the whole
	// physical position that it snaps to, which push_quad adds back
	// (origin_at).
	origin:           [2]i32,
	snapped:          [2]f32,
	// What the last frame took (stats.odin), for profiling.
	stats:            Frame_Stats,
	// Goes up whenever text would measure differently (measure_generation).
	measure_gen:      int,
}

// The fonts that microui measures text with (its callbacks take no user
// data).
@(private = "file")
g_fonts: ^[Font_Kind]Font_Slot

// slot_of returns the font that a microui handle refers to (font_style
// returns its face).
@(private = "file")
slot_of :: proc(fonts: ^[Font_Kind]Font_Slot, font: mu.Font) -> ^Font_Slot {
	kind := int(uintptr(font) & 0xf)
	if kind < len(Font_Kind) {
		return &fonts[Font_Kind(kind)]
	}
	return &fonts[.UI]
}

// lazy_font says whether a font's atlases wait until it is drawn with, rather
// than being made for every frame: the fonts that only some screens use.
@(private = "file")
lazy_font :: proc(kind: Font_Kind) -> bool {
	return kind != .UI && kind != .Chat
}

// heading_zoom sets the headings' fonts to their sizes for a chat zoom of
// `zoom`.
@(private = "file")
heading_zoom :: proc(r: ^Renderer, zoom: f32) {
	for factor, i in HEADING_ZOOM {
		slot := &r.fonts[Font_Kind(int(Font_Kind.Heading_1) + i)]
		slot.zoom = zoom * factor
		slot.font.zoom = zoom * factor
		slot.font.scale, slot.font.fallback.scale, slot.font.emoji.scale = 0, 0, 0
	}
}

// set_chat_zoom sets how much bigger the chat's text is than the UI's text
// (1 means the same size). Text measuring uses it immediately, and the glyphs
// are rasterized again for it in the next frame.
set_chat_zoom :: proc(r: ^Renderer, zoom: f32) {
	slot := &r.fonts[.Chat]
	if zoom == slot.zoom {
		return
	}
	slot.zoom = zoom
	slot.font.zoom = zoom
	r.measure_gen += 1
	// The next frame rebuilds them at the new size.
	slot.font.scale, slot.font.fallback.scale, slot.font.emoji.scale = 0, 0, 0
	heading_zoom(r, zoom)
}

// set_system_fonts turns the system's fonts for the characters that the
// bundled ones lack on or off (sysfont.odin). Text measuring uses the change
// immediately, and the fallback glyphs are drawn again in the next frame.
// Call it between frames.
set_system_fonts :: proc(r: ^Renderer, enabled: bool) {
	if !system_fonts_enable(&r.system, enabled) {
		return
	}
	// The atlases have glyphs of the other kind for the same characters.
	for &slot in r.fonts {
		if slot.font.fallback.side != 0 {
			glyph_atlas_reset(&slot.font.fallback, slot.font.fallback.scale)
		}
		gpu_texture_delete(&r.gpu, &slot.fallback_texture)
	}
}

// set_system_emoji turns the system's color emoji on or off
// (sysemoji_native.odin). Emoji take the same space either way, so only
// their pictures change, from the next frame on. Call it between frames.
set_system_emoji :: proc(r: ^Renderer, enabled: bool) {
	if !system_emoji_enable(&r.system, enabled) {
		return
	}
	r.measure_gen += 1
	for &slot in r.fonts {
		if slot.font.emoji.side != 0 {
			glyph_atlas_reset(&slot.font.emoji, slot.font.emoji.scale)
		}
		gpu_texture_delete(&r.gpu, &slot.emoji_texture)
	}
}

// system_emoji_font returns the name of the system's emoji font that emoji
// are drawn from, or "" if there is none we can draw (or they are off).
system_emoji_font :: proc(r: ^Renderer) -> string {
	if !r.system.emoji_enabled {
		return ""
	}
	return system_emoji_name(&r.system)
}

// set_system_fonts_language sets the user's language, which picks between
// fonts of the system's that have different shapes for the same characters
// (Chinese, Japanese and Korean). `locale` is a locale's name such as
// "ja-JP" or "de_DE.UTF-8".
set_system_fonts_language :: proc(r: ^Renderer, locale: string) {
	system_fonts_language(&r.system, locale)
}

// system_fonts_generation changes whenever set_system_fonts changes what text
// is drawn with, so that sizes worked out before can be worked out again.
system_fonts_generation :: proc(r: ^Renderer) -> int {
	return r.system.generation
}

// measure_generation changes whenever text would measure differently: the
// chat's zoom, the display's scale (glyphs' advances are rounded at it), or
// the system's fonts or emoji being switched. Widths or wrapping kept from an
// older generation have to be worked out again.
measure_generation :: proc(r: ^Renderer) -> int {
	return r.measure_gen + r.system.generation
}

// system_fonts_used returns the names of the system's fonts that text has
// been drawn with so far. In the temp allocator.
system_fonts_used :: proc(r: ^Renderer) -> []string {
	return system_fonts_in_use(&r.system)
}

// quad_indices returns the contents of the index buffer: two triangles per
// quad, with the same pattern every time. It is allocated in the temp
// allocator.
quad_indices :: proc() -> ^[MAX_QUADS * 6]u16 {
	indices := new([MAX_QUADS * 6]u16, context.temp_allocator)
	for q in 0 ..< MAX_QUADS {
		base := u16(q * 4)
		copy(indices[q * 6:], []u16{base, base + 1, base + 2, base + 2, base + 3, base})
	}
	return indices
}

// renderer_init sets up drawing into `window`, which was created with
// gpu_window_hints.
renderer_init :: proc(r: ^Renderer, window: glfw.WindowHandle) -> bool {
	for &slot in r.fonts {
		if !font_init(&slot.font) {
			for &other in r.fonts {
				font_destroy(&other.font)
			}
			return false
		}
		slot.zoom = 1
	}
	r.fonts[.Preview].zoom, r.fonts[.Preview].font.zoom = PREVIEW_ZOOM, PREVIEW_ZOOM
	r.fonts[.List].zoom, r.fonts[.List].font.zoom = LIST_ZOOM, LIST_ZOOM
	heading_zoom(r, 1)
	g_fonts = &r.fonts
	for &slot in r.fonts {
		slot.font.sys = &r.system
	}
	if !gpu_init(&r.gpu, window) {
		for &slot in r.fonts {
			font_destroy(&slot.font)
		}
		return false
	}
	r.icon_texture = gpu_texture_make(
		&r.gpu,
		.Alpha,
		mu.DEFAULT_ATLAS_WIDTH,
		mu.DEFAULT_ATLAS_HEIGHT,
		mu.default_atlas_alpha[:],
	)
	return true
}

renderer_destroy :: proc(r: ^Renderer) {
	for &slot in r.fonts {
		for &t in slot.textures {
			gpu_texture_delete(&r.gpu, &t)
		}
		gpu_texture_delete(&r.gpu, &slot.fallback_texture)
		gpu_texture_delete(&r.gpu, &slot.emoji_texture)
	}
	gpu_texture_delete(&r.gpu, &r.icon_texture)
	gpu_texture_delete(&r.gpu, &r.icons_texture)
	gpu_texture_delete(&r.gpu, &r.controls_texture)
	gpu_texture_delete(&r.gpu, &r.emoji_texture)
	icon_atlas_destroy(&r.icons)
	icon_atlas_destroy(&r.controls)
	system_fonts_destroy(&r.system)
	gpu_destroy(&r.gpu)
	for &slot in r.fonts {
		font_destroy(&slot.font)
	}
	// Nothing in here may outlive the device it was created on. The window
	// can be closed and created again (window_close), and a texture that was
	// left behind would then belong to somebody else.
	r^ = {}
}

// renderer_reset recreates everything on the GPU for the same window after
// the device was lost (gpu_lost). The atlases are rebuilt and uploaded when
// the next frame finds them missing.
renderer_reset :: proc(r: ^Renderer, window: glfw.WindowHandle) -> bool {
	for &slot in r.fonts {
		for &t in slot.textures {
			gpu_texture_delete(&r.gpu, &t)
		}
		gpu_texture_delete(&r.gpu, &slot.fallback_texture)
		gpu_texture_delete(&r.gpu, &slot.emoji_texture)
		slot.font.scale, slot.font.fallback.scale, slot.font.emoji.scale = 0, 0, 0
	}
	gpu_texture_delete(&r.gpu, &r.icon_texture)
	gpu_texture_delete(&r.gpu, &r.icons_texture)
	gpu_texture_delete(&r.gpu, &r.controls_texture)
	// The sheet's pixels are not kept. The client decodes it again when it
	// sees that the texture is missing (ui_images_frame).
	gpu_texture_delete(&r.gpu, &r.emoji_texture)
	gpu_destroy(&r.gpu)
	r.icons.scale, r.controls.scale = 0, 0
	if !gpu_init(&r.gpu, window) {
		return false
	}
	r.icon_texture = gpu_texture_make(
		&r.gpu,
		.Alpha,
		mu.DEFAULT_ATLAS_WIDTH,
		mu.DEFAULT_ATLAS_HEIGHT,
		mu.default_atlas_alpha[:],
	)
	return true
}

// ui_font_em is the em size of `font`, in logical pixels: what a browser
// calls its size, for the web client's text fields (ui_field_web.odin).
ui_font_em :: proc(font: mu.Font) -> f32 {
	f := &slot_of(g_fonts, font).font
	return f.em * f.zoom
}

// microui text metrics, in logical pixels.
ui_text_width :: proc(font: mu.Font, text: string) -> i32 {
	prof.zone("ui_text_width")
	return i32(math.ceil(font_text_width(&slot_of(g_fonts, font).font, text, font_style(font))))
}

ui_text_height :: proc(font: mu.Font) -> i32 {
	return font_line_height(&slot_of(g_fonts, font).font)
}

// render draws one frame of microui output into an fb_w x fb_h
// framebuffer. `scale` is the number of physical pixels per logical pixel
// (the display's density).
render :: proc(r: ^Renderer, ctx: ^mu.Context, fb_w, fb_h: i32, scale: f32, clear: mu.Color) {
	// Everything is snapped to physical pixels as round(v * scale) / scale,
	// which only lands on physical pixels if the projection maps a logical
	// pixel to exactly `scale` physical pixels on both axes. The layout's
	// logical size (window_metrics) is not necessarily exactly fb / scale,
	// because the framebuffer size is a whole number of pixels and the width
	// ratio does not have to match the height ratio. Projecting the layout
	// size instead would stretch everything by a fraction of a pixel that
	// depends on the window's size. At a scale of 1.5, for example, a
	// glyph's stem would move into the next pixel column as the window is
	// resized. So this projects fb / scale, which differs from the layout
	// size by less than a logical pixel at the right and bottom edges.
	view_w, view_h := f32(fb_w) / scale, f32(fb_h) / scale
	r.scale = scale
	r.stats = {cmd_bytes = int(ctx.command_list.idx)}
	shaping_frame(&r.system.shaping)
	if !gpu_begin(&r.gpu, fb_w, fb_h, view_w, view_h, clear) {
		return // minimized, or the device is lost
	}

	for kind in Font_Kind {
		// The preview and list fonts wait until they are drawn with
		// (Command_Text).
		slot := &r.fonts[kind]
		if !lazy_font(kind) {
			slot_prepare(r, slot, scale)
		} else {
			// Their fallback glyphs and emoji start again too once they run
			// out of room, though not in the middle of a frame.
			if slot.font.fallback.full {
				glyph_atlas_reset(&slot.font.fallback, slot.font.fallback.scale)
				gpu_texture_delete(&r.gpu, &slot.fallback_texture)
			}
			if slot.font.emoji.full {
				glyph_atlas_reset(&slot.font.emoji, slot.font.emoji.scale)
				gpu_texture_delete(&r.gpu, &slot.emoji_texture)
			}
		}
	}
	if scale != r.icons.scale {
		if icon_atlas_build(&r.icons, scale) {
			gpu_texture_delete(&r.gpu, &r.icons_texture)
			r.icons_texture = gpu_texture_make(
				&r.gpu,
				.Alpha,
				r.icons.width,
				r.icons.height,
				r.icons.pixels,
			)
		}
	}

	if r.control_scale > 0 && r.control_scale != scale && r.control_scale != r.controls.scale {
		if icon_atlas_build(&r.controls, r.control_scale) {
			gpu_texture_delete(&r.gpu, &r.controls_texture)
			r.controls_texture = gpu_texture_make(
				&r.gpu,
				.Alpha,
				r.controls.width,
				r.controls.height,
				r.controls.pixels,
			)
		}
	}

	r.bound, r.rgba = 0, false
	r.origin, r.snapped = {}, {}

	// Where each root container's commands start (after its head jump, which
	// next_command follows), so we can tell when a new root container
	// begins.
	Root :: struct {
		first: uintptr,
		pos:   [2]i32,
	}
	roots: [mu.ROOT_LIST_SIZE]Root
	for cnt, i in ctx.root_list.items[:ctx.root_list.idx] {
		roots[i] = {uintptr(cnt.head) + size_of(mu.Command_Jump), {cnt.rect.x, cnt.rect.y}}
	}

	cmd: ^mu.Command
	for variant in mu.next_command_iterator(ctx, &cmd) {
		for root in roots[:ctx.root_list.idx] {
			if root.first == uintptr(cmd) {
				origin_at(r, root.pos)
				break
			}
		}
		switch c in variant {
		case ^mu.Command_Text:
			r.stats.cmd_text += 1
			slot := slot_of(&r.fonts, c.font)
			kind := Font_Kind(uintptr(c.font) & 0xf)
			if lazy_font(kind) && slot.font.scale != scale * slot.font.zoom {
				slot_prepare(r, slot, scale)
			}
			style := font_style(c.font)
			font_cache_glyphs(&slot.font, c.str, style)
			upload_atlas(r, &slot.font.fallback, &slot.fallback_texture)
			upload_atlas(r, &slot.font.emoji, &slot.emoji_texture)
			if style != .Regular {
				for face in font_faces_used(&slot.font, c.str, style) {
					face_ready(r, slot, face)
				}
			}
			Emit :: struct {
				r:     ^Renderer,
				slot:  ^Font_Slot,
				color: mu.Color,
			}
			emit := Emit{r, slot, c.color}
			font_layout(
				&slot.font,
				c.str,
				f32(c.pos.x - r.origin.x),
				f32(c.pos.y - r.origin.y),
				&emit,
				proc(data: rawptr, q: Glyph_Quad) {
					e := (^Emit)(data)
					if q.color {
						// The system's emoji, like the sheet's below.
						use_texture(e.r, e.slot.emoji_texture, rgba = true)
						push_quad(
							e.r,
							{q.x0, q.y0, q.x1, q.y1},
							{q.u0, q.v0, q.u1, q.v1},
							{255, 255, 255, e.color.a},
						)
						return
					}
					if q.emoji {
						// The emoji keeps its own colors but takes the text's
						// opacity. Nothing is drawn until the sheet is decoded.
						if e.r.emoji_texture != 0 {
							use_texture(e.r, e.r.emoji_texture, rgba = true)
							push_quad(
								e.r,
								{q.x0, q.y0, q.x1, q.y1},
								{q.u0, q.v0, q.u1, q.v1},
								{255, 255, 255, e.color.a},
							)
						}
						return
					}
					use_texture(
						e.r,
						e.slot.fallback_texture if q.fallback else e.slot.textures[q.face],
					)
					push_quad(e.r, {q.x0, q.y0, q.x1, q.y1}, {q.u0, q.v0, q.u1, q.v1}, e.color)
				},
				style,
			)
		case ^mu.Command_Rect:
			r.stats.cmd_rect += 1
			w := rect_white(r)
			rect := local(r, c.rect)
			x0, x1 := snap_span(rect.x, rect.w, r.scale)
			y0, y1 := snap_span(rect.y, rect.h, r.scale)
			push_quad(r, {x0, y0, x1, y1}, {w.x, w.y, w.x, w.y}, c.color)
		case ^mu.Command_Icon:
			r.stats.cmd_icon += 1
			rect := local(r, c.rect)
			if c.id == BORDER_ICON {
				push_border(r, rect, c.color)
				continue
			}
			if c.id == INSIDE_BORDER_ICON {
				push_border(r, rect, c.color, inside = true)
				continue
			}
			if c.id == SHADOW_ICON {
				push_shadow(r, rect, c.color)
				continue
			}
			if c.id == SQUIGGLE_ICON {
				push_squiggle(r, rect, c.color)
				continue
			}
			if c.id == SLANT_ICON {
				push_slant(r, rect, c.color)
				continue
			}
			if shape, corners, radius, ok := rounded_of(c.id); ok {
				push_rounded(r, rect, c.color, shape, corners, radius)
				continue
			}
			if own, ok := own_icon(c.id); ok {
				draw_ui_icon(r, own, rect, c.color)
				continue
			}
			if index := int(c.id) - IMAGE_ICON_BASE; index >= 0 {
				draw_image(r, index, rect, c.color)
				continue
			}
			if index := int(c.id) - UI_ICON_BASE; index >= 0 {
				draw_ui_icon(r, Icon(index), rect, c.color)
				continue
			}
			use_texture(r, r.icon_texture)
			src := mu.default_atlas[c.id]
			x := f32(rect.x + (rect.w - src.w) / 2)
			y := f32(rect.y + (rect.h - src.h) / 2)
			A :: f32(mu.DEFAULT_ATLAS_WIDTH)
			push_quad(
				r,
				{x, y, x + f32(src.w), y + f32(src.h)},
				{f32(src.x) / A, f32(src.y) / A, f32(src.x + src.w) / A, f32(src.y + src.h) / A},
				c.color,
			)
		case ^mu.Command_Clip:
			r.stats.cmd_clip += 1
			flush(r, .Clip)
			set_clip(r, local(r, c.rect))
		case ^mu.Command_Jump:
			unreachable()
		}
	}
	flush(r, .End)
	gpu_end(&r.gpu)
}

// origin_at starts drawing a root container (a window or a popup) at `pos`.
// Everything in the container is snapped to physical pixels relative to where
// `pos` snaps, instead of each item being snapped from its own place on the
// screen. At a fractional scale those would round differently as the window
// moves (at a scale of 1.5, a point 1 logical pixel in from x = 10 is 1
// physical pixel past its border's rounded edge, while from x = 11 it is 2),
// so the title bar could come away from the border or a letter could shift in
// its box in some positions but not in others. This way the whole window
// moves by whole pixels as one.
@(private = "file")
origin_at :: proc(r: ^Renderer, pos: [2]i32) {
	r.origin = pos
	r.snapped = {math.round(f32(pos.x) * r.scale), math.round(f32(pos.y) * r.scale)}
}

// local converts a rect to be relative to the root container being drawn
// (origin_at).
@(private = "file")
local :: proc(r: ^Renderer, rect: mu.Rect) -> mu.Rect {
	return {rect.x - r.origin.x, rect.y - r.origin.y, rect.w, rect.h}
}

// slot_prepare makes sure a font's atlases are at the display's density. A
// zoomed font's atlases are at its own density (font.odin).
@(private = "file")
slot_prepare :: proc(r: ^Renderer, slot: ^Font_Slot, scale: f32) {
	// Regular's atlas is always present because rects are drawn from it.
	// The other faces' atlases are built when text in them is first drawn.
	at := scale * slot.font.zoom
	if at != slot.font.scale {
		font_set_scale(&slot.font, at)
		r.measure_gen += 1
	}
	face_ready(r, slot, .Regular)
	// The fallback glyphs' atlas fills up as text needs glyphs. It starts
	// empty at a new scale and is emptied again once it runs out of room.
	if at != slot.font.fallback.scale || slot.font.fallback.full {
		glyph_atlas_reset(&slot.font.fallback, at)
		gpu_texture_delete(&r.gpu, &slot.fallback_texture)
	}
	// The same for the system's color emoji.
	if at != slot.font.emoji.scale || slot.font.emoji.full {
		glyph_atlas_reset(&slot.font.emoji, at)
		gpu_texture_delete(&r.gpu, &slot.emoji_texture)
	}
}

// snap_span returns where a rect's edges go along one axis, in logical pixels
// on physical pixel boundaries, so borders stay crisp at fractional scales.
// Each edge is rounded on its own, which keeps neighboring rects meeting
// without gaps. However, it would also make a line that is one logical pixel
// thick one physical pixel thick in one place and two in the next, as the
// position moves across the rounding (at a scale of 1.5, x = 10 and x = 11
// are 15 and 16.5). So a thin rect (an underline, a caret or a separator)
// gets the same thickness everywhere, rounded down, and only its start is
// snapped. That would open gaps where lines meet, so the borders of boxes are
// not drawn as separate lines but as a whole (push_border).
@(private)
snap_span :: proc(start, size: i32, s: f32) -> (a, b: f32) {
	first := math.round(f32(start) * s)
	physical := f32(size) * s
	if size > 0 && size <= THIN_RECT {
		return first / s, (first + max(1, math.floor(physical + 0.001))) / s
	}
	return first / s, math.round(f32(start + size) * s) / s
}

// Rects this many logical pixels thick or less are lines (snap_span).
@(private)
THIN_RECT :: 2

// own_icon returns our icon to draw in place of one of microui's, whose
// pictures are bitmaps for a single density.
@(private = "file")
own_icon :: proc(id: mu.Icon) -> (Icon, bool) {
	#partial switch id {
	case .CLOSE:
		return .Close, true
	case .CHECK:
		return .Check, true
	case .COLLAPSED:
		return .Collapsed, true
	case .EXPANDED:
		return .Expanded, true
	case .RESIZE:
		return .Resize, true
	}
	return {}, false
}

// push_border draws a border inside `rect`. Its edges are snapped to physical
// pixels like a rect's are, and all its sides have the same thickness, which
// is the whole number of pixels that a logical pixel comes to (rounded down).
// If it were drawn as four lines that each snap on their own (like microui's
// draw_box), the sides could come apart at the corners or vary in thickness.
// With `inside` set, it instead fills the area that the border surrounds.
@(private = "file")
push_border :: proc(r: ^Renderer, rect: mu.Rect, color: mu.Color, inside := false) {
	if rect.w <= 0 || rect.h <= 0 {
		return
	}
	s := r.scale
	x0, y0 := math.round(f32(rect.x) * s), math.round(f32(rect.y) * s)
	x1, y1 := math.round(f32(rect.x + rect.w) * s), math.round(f32(rect.y + rect.h) * s)
	push_border_px(r, {x0, y0, x1, y1}, color, inside)
}

// push_border_px is push_border for a box already snapped, in physical pixels
// ({x0, y0, x1, y1}).
@(private = "file")
push_border_px :: proc(r: ^Renderer, box: [4]f32, color: mu.Color, inside := false) {
	s := r.scale
	w := rect_white(r)
	uv := [4]f32{w.x, w.y, w.x, w.y}
	x0, y0, x1, y1 := box[0], box[1], box[2], box[3]
	t := min(line_thickness(s), (x1 - x0) / 2, (y1 - y0) / 2)
	if inside {
		push_quad(r, [4]f32{x0 + t, y0 + t, x1 - t, y1 - t} / s, uv, color)
		return
	}
	push_quad(r, [4]f32{x0, y0, x1, y0 + t} / s, uv, color)
	push_quad(r, [4]f32{x0, y1 - t, x1, y1} / s, uv, color)
	push_quad(r, [4]f32{x0, y0 + t, x0 + t, y1 - t} / s, uv, color)
	push_quad(r, [4]f32{x1 - t, y0 + t, x1, y1 - t} / s, uv, color)
}

// push_slant draws a triangle (draw_slant) one row of physical pixels at a
// time: solid up to the slanted edge, and the pixels the edge crosses as
// transparent as they are uncovered, like a squiggle's.
@(private = "file")
push_slant :: proc(r: ^Renderer, rect: mu.Rect, color: mu.Color) {
	s := r.scale
	w := rect_white(r)
	uv := [4]f32{w.x, w.y, w.x, w.y}
	x0, x1 := math.round(f32(rect.x) * s), math.round(f32(rect.x + rect.w) * s)
	y0, y1 := math.round(f32(rect.y) * s), math.round(f32(rect.y + rect.h) * s)
	if x1 <= x0 || y1 <= y0 {
		return
	}
	// Where the slanted edge is at a height y.
	edge :: proc(x0, x1, y0, y1, y: f32) -> f32 {
		return x1 - (x1 - x0) * (y - y0) / (y1 - y0)
	}
	SUB :: 4 // rows sampled in a pixel, for how much of it the edge leaves covered
	for y := y0; y < y1; y += 1 {
		right, left := edge(x0, x1, y0, y1, y), edge(x0, x1, y0, y1, y + 1)
		solid := math.floor(left)
		if solid > x0 {
			push_quad(r, [4]f32{x0, y, solid, y + 1} / s, uv, color)
		}
		for x := max(solid, x0); x < math.ceil(right); x += 1 {
			cover: f32
			for i in 0 ..< SUB {
				cover += clamp(edge(x0, x1, y0, y1, y + (f32(i) + 0.5) / SUB) - x, 0, 1)
			}
			cover /= SUB
			if cover <= 0.01 {
				continue
			}
			c := color
			c.a = u8(f32(color.a) * min(cover, 1) + 0.5)
			push_quad(r, [4]f32{x, y, x + 1, y + 1} / s, uv, c)
		}
	}
}

// push_squiggle draws a squiggle (see squiggle.odin).
@(private = "file")
push_squiggle :: proc(r: ^Renderer, rect: mu.Rect, color: mu.Color) {
	s := r.scale
	w := rect_white(r)
	uv := [4]f32{w.x, w.y, w.x, w.y}
	x0, x1 := math.round(f32(rect.x) * s), math.round(f32(rect.x + rect.w) * s)
	y1 := math.round(f32(rect.y + rect.h) * s)
	y0 := y1 - math.round(SQUIGGLE_HEIGHT * s)
	// A part of a pixel: the color with as much of its alpha as is covered.
	part :: proc(r: ^Renderer, x, y, cover: f32, uv: [4]f32, color: mu.Color) {
		if cover <= 0.01 {
			return
		}
		c := color
		c.a = u8(f32(color.a) * min(cover, 1) + 0.5)
		push_quad(r, [4]f32{x, y, x + 1, y + 1} / r.scale, uv, c)
	}
	for x, i := x0, 0; x < x1; x, i = x + 1, i + 1 {
		top, bottom := squiggle_column(i, y0, y1, s)
		first, last := math.floor(top), math.ceil(bottom) - 1
		if first == last {
			part(r, x, first, bottom - top, uv, color)
			continue
		}
		part(r, x, first, first + 1 - top, uv, color)
		if last > first + 1 {
			push_quad(r, [4]f32{x, first + 1, x + 1, last} / s, uv, color)
		}
		part(r, x, last, bottom - last, uv, color)
	}
}

// push_shadow draws the shadow of a window `rect` (draw_shadow), from the
// shadow's tile (Corner_Tiles): its corners, the tile mirrored; its edges,
// the tile's last column or row stretched; and its middle, solid. Nothing is
// drawn for a window too small for the corners to fit.
@(private = "file")
push_shadow :: proc(r: ^Renderer, rect: mu.Rect, color: mu.Color) {
	slot := &r.fonts[.UI]
	fc := &slot.font.faces[.Regular]
	tiles := &fc.corners
	if slot.textures[.Regular] == 0 || tiles.shadow_side == 0 {
		return
	}
	s := r.scale
	Q := f32(tiles.shadow_side)
	blur := math.round(SHADOW_BLUR * s)
	x0 := math.round(f32(rect.x) * s) - blur
	y0 := math.round(f32(rect.y + SHADOW_DROP) * s) - blur
	x1 := math.round(f32(rect.x + rect.w) * s) + blur
	y1 := math.round(f32(rect.y + rect.h + SHADOW_DROP) * s) + blur
	if x1 - x0 < 2 * Q || y1 - y0 < 2 * Q {
		return // too small to have one
	}
	use_texture(r, slot.textures[.Regular])
	box :: proc(r: ^Renderer, x0, y0, x1, y1: f32, uv: [4]f32, color: mu.Color) {
		if x1 > x0 && y1 > y0 {
			push_quad(r, [4]f32{x0, y0, x1, y1} / r.scale, uv, color)
		}
	}
	W, H := f32(fc.width), f32(fc.height)
	at := tiles.shadow
	u0, v0 := f32(at.x) / W, f32(at.y) / H
	u1, v1 := (f32(at.x) + Q) / W, (f32(at.y) + Q) / H
	// The tile's last column and row, stretched along the edges.
	uc, vc := (f32(at.x) + Q - 0.5) / W, (f32(at.y) + Q - 0.5) / H
	box(r, x0, y0, x0 + Q, y0 + Q, {u0, v0, u1, v1}, color)
	box(r, x1 - Q, y0, x1, y0 + Q, {u1, v0, u0, v1}, color)
	box(r, x0, y1 - Q, x0 + Q, y1, {u0, v1, u1, v0}, color)
	box(r, x1 - Q, y1 - Q, x1, y1, {u1, v1, u0, v0}, color)
	box(r, x0 + Q, y0, x1 - Q, y0 + Q, {uc, v0, uc, v1}, color)
	box(r, x0 + Q, y1 - Q, x1 - Q, y1, {uc, v1, uc, v0}, color)
	box(r, x0, y0 + Q, x0 + Q, y1 - Q, {u0, vc, u1, vc}, color)
	box(r, x1 - Q, y0 + Q, x1, y1 - Q, {u1, vc, u0, vc}, color)
	w := fc.white
	box(r, x0 + Q, y0 + Q, x1 - Q, y1 - Q, {w.x, w.y, w.x, w.y}, color)
}

// push_rounded draws a rounded rect (draw_rounded): straight parts as rects and
// the rounded corners from the tiles in the UI font's atlas (corners.odin).
// Its edges are snapped like push_border's, and the corners take a whole
// number of physical pixels, so that the tiles land on them texel for pixel.
@(private = "file")
push_rounded :: proc(
	r: ^Renderer,
	rect: mu.Rect,
	color: mu.Color,
	shape: Rounded_Shape,
	corners: Corners,
	radius: i32,
) {
	if rect.w <= 0 || rect.h <= 0 {
		return
	}
	slot := &r.fonts[.UI]
	fc := &slot.font.faces[.Regular]
	tiles := &fc.corners
	if slot.textures[.Regular] == 0 || len(tiles.at) == 0 {
		return
	}
	s := r.scale
	x0, y0 := math.round(f32(rect.x) * s), math.round(f32(rect.y) * s)
	x1, y1 := math.round(f32(rect.x + rect.w) * s), math.round(f32(rect.y + rect.h) * s)
	// Out a line from the snapped rect (draw_rounded_outside).
	out := shape == .Fill_Out || shape == .Border_Out
	grow := line_thickness(s) if out else 0
	x0, y0, x1, y1 = x0 - grow, y0 - grow, x1 + grow, y1 + grow
	border := shape == .Border || shape == .Border_Out
	t := min(line_thickness(s), (x1 - x0) / 2, (y1 - y0) / 2)
	R := min(
		math.round(f32(radius) * s) + grow,
		math.floor((x1 - x0) / 2),
		math.floor((y1 - y0) / 2),
		f32(len(tiles.at)),
	)
	if R < 1 || corners == {} || (border && t != tiles.ring) {
		// Nothing left to round, or a rect too small for a ring.
		switch {
		case border:
			push_border_px(r, {x0, y0, x1, y1}, color)
		case out:
			w := rect_white(r)
			push_quad(r, [4]f32{x0, y0, x1, y1} / s, {w.x, w.y, w.x, w.y}, color)
		case:
			w := rect_white(r)
			fx0, fx1 := snap_span(rect.x, rect.w, s)
			fy0, fy1 := snap_span(rect.y, rect.h, s)
			push_quad(r, {fx0, fy0, fx1, fy1}, {w.x, w.y, w.x, w.y}, color)
		}
		return
	}

	use_texture(r, slot.textures[.Regular])
	w := fc.white
	white := [4]f32{w.x, w.y, w.x, w.y}
	box :: proc(r: ^Renderer, x0, y0, x1, y1: f32, uv: [4]f32, color: mu.Color) {
		if x1 > x0 && y1 > y0 {
			push_quad(r, [4]f32{x0, y0, x1, y1} / r.scale, uv, color)
		}
	}
	// How far each corner's rounding reaches along the edges.
	tl := R if .Top_Left in corners else 0
	tr := R if .Top_Right in corners else 0
	bl := R if .Bottom_Left in corners else 0
	br := R if .Bottom_Right in corners else 0

	kind := Corner_Kind.Ring if border else .Fill
	at := tiles.at[int(R) - 1][kind]
	W, H := f32(fc.width), f32(fc.height)
	u0, v0 := f32(at.x) / W, f32(at.y) / H
	u1, v1 := (f32(at.x) + R) / W, (f32(at.y) + R) / H
	// The tile is the top left corner; the others are it mirrored.
	if tl > 0 do box(r, x0, y0, x0 + R, y0 + R, {u0, v0, u1, v1}, color)
	if tr > 0 do box(r, x1 - R, y0, x1, y0 + R, {u1, v0, u0, v1}, color)
	if bl > 0 do box(r, x0, y1 - R, x0 + R, y1, {u0, v1, u1, v0}, color)
	if br > 0 do box(r, x1 - R, y1 - R, x1, y1, {u1, v1, u0, v0}, color)

	if border {
		box(r, x0 + tl, y0, x1 - tr, y0 + t, white, color)
		box(r, x0 + bl, y1 - t, x1 - br, y1, white, color)
		box(r, x0, y0 + (tl if tl > 0 else t), x0 + t, y1 - (bl if bl > 0 else t), white, color)
		box(r, x1 - t, y0 + (tr if tr > 0 else t), x1, y1 - (br if br > 0 else t), white, color)
		return
	}
	// Bands across the top and the bottom between the corners, and all of
	// the middle.
	top, bottom := max(tl, tr), max(bl, br)
	box(r, x0 + tl, y0, x1 - tr, y0 + top, white, color)
	box(r, x0 + bl, y1 - bottom, x1 - br, y1, white, color)
	box(r, x0, y0 + top, x1, y1 - bottom, white, color)
}

// face_ready makes sure a face's atlas is built for the font's scale and
// uploaded to the GPU.
@(private = "file")
face_ready :: proc(r: ^Renderer, slot: ^Font_Slot, face: Font_Style) {
	fc := &slot.font.faces[face]
	if font_build_atlas(&slot.font, face) || (slot.textures[face] == 0 && fc.pixels != nil) {
		r.stats.atlas_uploads += 1
		gpu_texture_delete(&r.gpu, &slot.textures[face])
		slot.textures[face] = gpu_texture_make(&r.gpu, .Alpha, fc.width, fc.height, fc.pixels)
	}
}

// upload_atlas uploads the rows of a glyph atlas (the fallback glyphs' or
// the color emoji's) that have changed to its texture, and creates the
// texture the first time. Glyphs are only ever added to empty room, so quads
// that are already waiting to be drawn still find their glyphs.
@(private = "file")
upload_atlas :: proc(r: ^Renderer, a: ^Glyph_Atlas, texture: ^Gpu_Texture) {
	if a.dirty_y1 <= a.dirty_y0 {
		return
	}
	r.stats.atlas_uploads += 1
	kind: Texture_Kind = .Rgba if a.rgba else .Alpha
	if texture^ == 0 {
		texture^ = gpu_texture_make(&r.gpu, kind, a.side, a.side, a.pixels)
	} else {
		row := int(a.side) * glyph_atlas_bytes(a)
		rows := a.pixels[int(a.dirty_y0) * row:int(a.dirty_y1) * row]
		gpu_texture_update_rows(&r.gpu, texture^, a.side, a.dirty_y0, a.dirty_y1, rows, kind)
	}
	a.dirty_y0, a.dirty_y1 = a.side, 0
}

// rect_white returns the position of the white texel to use for a rect. It
// is in whichever font atlas is currently bound, because they all have one, so
// that rects between glyphs (such as the frame of each button around its emoji
// in the emoji picker) do not each switch textures and cost a draw call.
// Otherwise it is in the UI font's atlas, which gets bound. The emoji sheet
// has a white texel too, which a run of emoji uses.
@(private = "file")
rect_white :: proc(r: ^Renderer) -> [2]f32 {
	if r.bound != 0 && r.rgba && r.bound == r.emoji_texture {
		return emoji_white()
	}
	if r.bound != 0 && r.rgba {
		for &slot in r.fonts {
			if r.bound == slot.emoji_texture {
				if uv, ok := glyph_atlas_white(&slot.font.emoji); ok {
					return uv
				}
			}
		}
	}
	if r.bound != 0 && !r.rgba {
		for &slot in r.fonts {
			if r.bound == slot.fallback_texture {
				if uv, ok := glyph_atlas_white(&slot.font.fallback); ok {
					return uv
				}
			}
			for t, face in slot.textures {
				if r.bound == t && slot.font.faces[face].pixels != nil {
					return slot.font.faces[face].white
				}
			}
		}
	}
	ui_font := &r.fonts[.UI]
	use_texture(r, ui_font.textures[.Regular])
	return ui_font.font.faces[.Regular].white
}

@(private = "file")
use_texture :: proc(r: ^Renderer, tex: Gpu_Texture, rgba := false) {
	if r.bound != tex || r.rgba != rgba {
		flush(r, .Texture)
		r.bound, r.rgba = tex, rgba
	}
}

// draw_image draws one of this frame's chat images. They arrive as icon
// commands so that microui clips and layers them like everything else.
@(private = "file")
draw_image :: proc(r: ^Renderer, index: int, rect: mu.Rect, color: mu.Color) {
	if r.images == nil || index >= len(r.images) {
		return
	}
	img := r.images[index]
	use_texture(r, img.texture, rgba = true)
	uv := img.uv
	if uv == {} {
		uv = {0, 0, 1, 1}
	}
	// Place the image on whole physical pixels and give it the same number
	// of pixels wherever it is. Otherwise a picture that falls between
	// pixels is smudged across them, and differently so as it moves (for
	// example a dot beside a name while the window is resized).
	s := r.scale
	x0, y0 := math.round(f32(rect.x) * s), math.round(f32(rect.y) * s)
	x1, y1 := x0 + math.round(f32(rect.w) * s), y0 + math.round(f32(rect.h) * s)
	if img.grow > 0 {
		g := math.round(f32(img.grow) * s)
		x0, y0, x1, y1 = x0 - g, y0 - g, x1 + g, y1 + g
	}
	if img.inset > 0 {
		t := f32(img.inset) * line_thickness(s)
		x0, y0, x1, y1 = x0 + t, y0 + t, x1 - t, y1 - t
		if x1 <= x0 || y1 <= y0 {
			return
		}
	}
	push_quad(r, [4]f32{x0, y0, x1, y1} / s, {uv[0], uv[1], uv[2], uv[3]}, color)
}

// draw_ui_icon draws one of our own icons (icons.odin), centered in the space
// that the layout gave it. It is drawn at the size it was rasterized for and
// snapped to physical pixels, so it stays as crisp as the text next to it.
@(private = "file")
draw_ui_icon :: proc(r: ^Renderer, icon: Icon, rect: mu.Rect, color: mu.Color) {
	if r.icons.side == 0 || int(icon) >= ICON_SLOTS {
		return
	}
	atlas, texture := &r.icons, r.icons_texture
	if icon >= .Minimize &&
	   icon <= .Close &&
	   r.controls.scale == r.control_scale &&
	   r.controls.side > 0 {
		atlas, texture = &r.controls, r.controls_texture
	}
	use_texture(r, texture)
	side := f32(atlas.side) / r.scale
	snap :: proc(v: f32, s: f32) -> f32 {return math.round(v * s) / s}
	x := snap(f32(rect.x) + (f32(rect.w) - side) / 2, r.scale)
	y := snap(f32(rect.y) + (f32(rect.h) - side) / 2, r.scale)
	u0 := f32(int(icon) * int(atlas.side)) / f32(atlas.width)
	u1 := f32((int(icon) + 1) * int(atlas.side)) / f32(atlas.width)
	push_quad(r, {x, y, x + side, y + side}, {u0, 0, u1, 1}, color)
}

// dst and uv are {x0, y0, x1, y1}.
@(private = "file")
push_quad :: proc(r: ^Renderer, dst, uv: [4]f32, color: mu.Color) {
	if r.quads == MAX_QUADS {
		flush(r, .Full)
	}
	c := [4]u8{color.r, color.g, color.b, color.a}
	// Convert from the root container's coordinates back to the screen
	// (origin_at).
	o := r.snapped / r.scale
	p := dst + {o.x, o.y, o.x, o.y}
	v := r.vertices[r.quads * 4:]
	v[0] = {{p[0], p[1]}, {uv[0], uv[1]}, c}
	v[1] = {{p[2], p[1]}, {uv[2], uv[1]}, c}
	v[2] = {{p[2], p[3]}, {uv[2], uv[3]}, c}
	v[3] = {{p[0], p[3]}, {uv[0], uv[3]}, c}
	r.quads += 1
}

@(private = "file")
flush :: proc(r: ^Renderer, why: Flush_Reason) {
	if r.quads == 0 {
		return
	}
	r.stats.quads += r.quads
	r.stats.draws += 1
	r.stats.flushes[why] += 1
	start := time.tick_now()
	gpu_draw(&r.gpu, r.vertices[:r.quads * 4], r.bound, .Rgba if r.rgba else .Alpha)
	r.stats.submit += time.tick_since(start)
	r.quads = 0
}

@(private = "file")
set_clip :: proc(r: ^Renderer, rect: mu.Rect) {
	s := r.scale
	o := r.snapped
	x0 := o.x + math.round(f32(rect.x) * s)
	x1 := o.x + math.round(f32(rect.x + rect.w) * s)
	y0 := o.y + math.round(f32(rect.y) * s)
	y1 := o.y + math.round(f32(rect.y + rect.h) * s)
	gpu_clip(&r.gpu, i32(x0), i32(y0), i32(x1 - x0), i32(y1 - y0))
}

// A character of a line of text as it is laid out: where it is in the text
// and where it is drawn. In a line with right-to-left text the characters
// aren't drawn in the order of the text, so this is what a caret, a click
// or a selection in such a line goes by (ui_bidi.odin).
Char_Span :: struct {
	at:     int, // the character's byte offset in the text
	x0, x1: f32, // its left and right edges, from the line's start (logical pixels)
	rtl:    bool, // in a right-to-left run: its leading edge is x1
	line_rtl: bool, // the line is right to left, so its left end is where its text ends
	joined: bool, // it continues the grapheme before it: the caret doesn't stop in front of it
}

// text_is_shaped returns whether `text` is shaped (and put in visual order)
// when drawn in `font`, so that its characters aren't where the widths of
// the text before them say.
text_is_shaped :: proc(font: mu.Font, text: string) -> bool {
	if g_fonts == nil {
		return false
	}
	return needs_shaping(&slot_of(g_fonts, font).font, text)
}

// text_spans returns where each character of a shaped `text` is drawn in
// `font`, one span per character in the order of the text. The characters
// that the font draws as one glyph (a cluster: a ligature, a letter with its
// marks) share that glyph's width. In the temp allocator.
text_spans :: proc(font: mu.Font, text: string) -> []Char_Span {
	slot := slot_of(g_fonts, font)
	f := &slot.font
	sh := shaped_text(f, font_style(font), text)
	n := utf8.rune_count(text)
	spans := make([]Char_Span, n, context.temp_allocator)
	i := 0
	for _, at in text {
		spans[i].at = at
		spans[i].line_rtl = sh.rtl
		spans[i].joined = i < len(sh.joined) && sh.joined[i]
		i += 1
	}
	// Each cluster's extent, by its first character.
	Cluster :: struct {
		x0, x1: f32,
		rtl:    bool,
		seen:   bool,
	}
	clusters := make([]Cluster, n + 1, context.temp_allocator)
	for g in sh.glyphs {
		if g.at < 0 || g.at >= n {
			continue
		}
		c := &clusters[g.at]
		x0, x1 := g.x * f.zoom, (g.x + g.w) * f.zoom
		if !c.seen {
			c^ = {x0, x1, g.rtl, true}
		} else {
			c.x0, c.x1 = min(c.x0, x0), max(c.x1, x1)
		}
	}
	// A cluster covers its first character and those after it up to the
	// next cluster's, which share its width, in its direction.
	start := 0
	for start < n {
		end := start + 1
		for end < n && !clusters[end].seen {
			end += 1
		}
		c := clusters[start]
		if !c.seen {
			// Characters before the first glyph (removed by the shaper).
			for k in start ..< end {
				spans[k].x0, spans[k].x1 = 0, 0
			}
			start = end
			continue
		}
		step := (c.x1 - c.x0) / f32(end - start)
		for k in start ..< end {
			j := f32(k - start)
			if c.rtl {
				spans[k].x0, spans[k].x1 = c.x1 - (j + 1) * step, c.x1 - j * step
			} else {
				spans[k].x0, spans[k].x1 = c.x0 + j * step, c.x0 + (j + 1) * step
			}
			spans[k].rtl = c.rtl
		}
		start = end
	}
	if sh.rtl {
		// A right-to-left line is drawn from its right end, the end of the
		// room its width rounded up takes (font_layout), so the characters
		// are that much further right than their glyphs' pen positions.
		w := sh.width * f.zoom
		pad := math.ceil(w) - w
		for &s in spans {
			s.x0 += pad
			s.x1 += pad
		}
	}
	return spans
}
