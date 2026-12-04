#+build !windows
#+build !darwin
package render

import "core:time"
import "client:platform"
import gl "client:wgl"
import glfw "client:wglfw"
import log "common:wlog"
import mu "vendor:microui"

// The renderer's OpenGL 3.3 backend (WebGL 2 in a browser), used everywhere
// except Windows and macOS. The context lives in the window, so it is created
// and destroyed together with the window (see window_open).

Gpu :: struct {
	program:  u32,
	vao:      u32,
	vbo:      u32,
	ebo:      u32,
	u_screen: i32,
	u_rgba:   i32,
	fb_h:     i32, // for flipping clip rects, which GL counts from the bottom
	window:   glfw.WindowHandle,
}

// WebGL 2 uses GLSL ES 3.00. For these shaders it is the same language as
// desktop GLSL 3.30, except that it needs its own version line and a default
// precision for floats.
@(private = "file")
SHADER_HEADER ::
	"#version 300 es\nprecision highp float;\n" when platform.WEB else "#version 330 core\n"

@(private = "file")
VERTEX_SHADER ::
	SHADER_HEADER +
	`layout(location = 0) in vec2 a_pos;
layout(location = 1) in vec2 a_uv;
layout(location = 2) in vec4 a_color;
uniform vec2 u_screen;
out vec2 v_uv;
out vec4 v_color;
void main() {
	v_uv = a_uv;
	v_color = a_color;
	gl_Position = vec4(a_pos.x / u_screen.x * 2.0 - 1.0, 1.0 - a_pos.y / u_screen.y * 2.0, 0.0, 1.0);
}
`

@(private = "file")
FRAGMENT_SHADER ::
	SHADER_HEADER +
	`in vec2 v_uv;
in vec4 v_color;
uniform sampler2D u_atlas;
// The atlases store coverage in their red channel. Chat images are ordinary
// color textures.
uniform bool u_rgba;
out vec4 frag;
void main() {
	vec4 t = texture(u_atlas, v_uv);
	frag = u_rgba ? vec4(t.rgb * v_color.rgb, t.a * v_color.a) : vec4(v_color.rgb, v_color.a * t.r);
}
`

// gpu_window_hints asks GLFW for a window with the context we draw with.
gpu_window_hints :: proc() {
	glfw.WindowHint(glfw.CONTEXT_VERSION_MAJOR, 3)
	glfw.WindowHint(glfw.CONTEXT_VERSION_MINOR, 3)
	glfw.WindowHint(glfw.OPENGL_PROFILE, glfw.OPENGL_CORE_PROFILE)
	when platform.WEB {
		// Use an opaque canvas (WebGL's alpha: false). Otherwise the browser
		// shows what is behind it wherever alpha is below 1.
		glfw.WindowHint(glfw.ALPHA_BITS, 0)
	}
}

GPU_REQUIREMENT :: "OpenGL 3.3"

gpu_init :: proc(g: ^Gpu, window: glfw.WindowHandle) -> bool {
	g.window = window
	glfw.MakeContextCurrent(window)
	gl.load_up_to(3, 3, glfw.gl_set_proc_address)

	program, ok := gl.load_shaders_source(VERTEX_SHADER, FRAGMENT_SHADER)
	if !ok {
		log.error("gpu: the shaders didn't compile")
		return false
	}
	g.program = program
	g.u_screen = gl.GetUniformLocation(program, "u_screen")
	g.u_rgba = gl.GetUniformLocation(program, "u_rgba")

	gl.GenVertexArrays(1, &g.vao)
	gl.BindVertexArray(g.vao)

	gl.GenBuffers(1, &g.vbo)
	gl.BindBuffer(gl.ARRAY_BUFFER, g.vbo)
	gl.BufferData(gl.ARRAY_BUFFER, MAX_QUADS * 4 * size_of(Vertex), nil, gl.DYNAMIC_DRAW)
	gl.EnableVertexAttribArray(0)
	gl.VertexAttribPointer(0, 2, gl.FLOAT, false, size_of(Vertex), offset_of(Vertex, pos))
	gl.EnableVertexAttribArray(1)
	gl.VertexAttribPointer(1, 2, gl.FLOAT, false, size_of(Vertex), offset_of(Vertex, uv))
	gl.EnableVertexAttribArray(2)
	gl.VertexAttribPointer(2, 4, gl.UNSIGNED_BYTE, true, size_of(Vertex), offset_of(Vertex, color))

	indices := quad_indices()
	gl.GenBuffers(1, &g.ebo)
	gl.BindBuffer(gl.ELEMENT_ARRAY_BUFFER, g.ebo)
	gl.BufferData(gl.ELEMENT_ARRAY_BUFFER, size_of(indices^), indices, gl.STATIC_DRAW)
	gl.BindVertexArray(0)
	return true
}

gpu_destroy :: proc(g: ^Gpu) {
	gl.DeleteBuffers(1, &g.ebo)
	gl.DeleteBuffers(1, &g.vbo)
	gl.DeleteVertexArrays(1, &g.vao)
	gl.DeleteProgram(g.program)
	g^ = {}
}

// gpu_lost returns whether the device has been lost and has to be set up
// again (renderer_reset). An OpenGL context does not report this.
gpu_lost :: proc(g: ^Gpu) -> bool {
	return false
}

// gpu_swap_interval sets how many display refreshes a present waits for:
// 1 for vsync, 0 to not wait (see set_swap_pace).
gpu_swap_interval :: proc(g: ^Gpu, interval: i32) {
	glfw.SwapInterval(interval)
}

// gpu_begin starts a frame cleared to `clear`, projecting view_w x view_h
// logical pixels onto the fb_w x fb_h framebuffer. It returns false when
// there is nothing to draw into.
gpu_begin :: proc(g: ^Gpu, fb_w, fb_h: i32, view_w, view_h: f32, clear: mu.Color) -> bool {
	g.fb_h = fb_h
	gl.Viewport(0, 0, fb_w, fb_h)
	gl.Disable(gl.SCISSOR_TEST)
	gl.ClearColor(f32(clear.r) / 255, f32(clear.g) / 255, f32(clear.b) / 255, 1)
	gl.Clear(gl.COLOR_BUFFER_BIT)

	gl.Enable(gl.BLEND)
	// Color blends over what is already there, while alpha stays at the
	// clear value of 1. Blending alpha too would leave anti-aliased edges
	// (text, circles) partly see-through, and the browser would show the
	// page behind the canvas through them.
	gl.BlendFuncSeparate(gl.SRC_ALPHA, gl.ONE_MINUS_SRC_ALPHA, gl.ONE, gl.ONE_MINUS_SRC_ALPHA)
	gl.Enable(gl.SCISSOR_TEST)
	gl.Scissor(0, 0, fb_w, fb_h)

	gl.UseProgram(g.program)
	gl.Uniform2f(g.u_screen, view_w, view_h)
	gl.BindVertexArray(g.vao)
	gl.BindBuffer(gl.ARRAY_BUFFER, g.vbo)
	gl.ActiveTexture(gl.TEXTURE0)
	return true
}

gpu_end :: proc(g: ^Gpu) {
	gl.BindVertexArray(0)
}

gpu_present :: proc(g: ^Gpu) {
	glfw.SwapBuffers(g.window)
}

// gpu_clip limits drawing to a rect of physical pixels, with the origin at
// the top left.
gpu_clip :: proc(g: ^Gpu, x, y, w, h: i32) {
	gl.Scissor(x, g.fb_h - y - h, w, h)
}

// gpu_draw draws quads (four vertices each, see quad_indices) from `tex`.
gpu_draw :: proc(g: ^Gpu, vertices: []Vertex, tex: Gpu_Texture, kind: Texture_Kind) {
	gl.BindTexture(gl.TEXTURE_2D, u32(tex))
	gl.Uniform1i(g.u_rgba, 1 if kind == .Rgba else 0)
	gl.BufferSubData(gl.ARRAY_BUFFER, 0, len(vertices) * size_of(Vertex), raw_data(vertices))
	gl.DrawElements(gl.TRIANGLES, i32(len(vertices) / 4 * 6), gl.UNSIGNED_SHORT, nil)
}

// gpu_texture_make creates a width x height texture from `pixels` (one byte
// per pixel for .Alpha, four for .Rgba). Without pixels the texture is left
// empty for the page's video decoder to fill (video/web.odin). With
// `mipmaps`, an .Rgba texture with pixels gets smaller copies of itself so it
// still looks smooth when drawn much smaller than its size (such as the edges
// of round pictures). Do not use this for atlases, because their cells would
// bleed into each other.
gpu_texture_make :: proc(
	g: ^Gpu,
	kind: Texture_Kind,
	width, height: i32,
	pixels: []u8,
	mipmaps := false,
) -> Gpu_Texture {
	tex: u32
	gl.GenTextures(1, &tex)
	gl.BindTexture(gl.TEXTURE_2D, tex)
	if pixels != nil {
		gl.PixelStorei(gl.UNPACK_ALIGNMENT, 1)
		switch kind {
		case .Alpha:
			gl.TexImage2D(
				gl.TEXTURE_2D,
				0,
				gl.R8,
				width,
				height,
				0,
				gl.RED,
				gl.UNSIGNED_BYTE,
				raw_data(pixels),
			)
		case .Rgba:
			gl.TexImage2D(
				gl.TEXTURE_2D,
				0,
				gl.RGBA8,
				width,
				height,
				0,
				gl.RGBA,
				gl.UNSIGNED_BYTE,
				raw_data(pixels),
			)
		}
	}
	filter: i32 = gl.NEAREST if kind == .Alpha else gl.LINEAR
	min_filter := filter
	// Only do this once there are pixels, because a mipmap filter on a
	// texture without its smaller copies samples black.
	if mipmaps && kind == .Rgba && pixels != nil {
		gl.GenerateMipmap(gl.TEXTURE_2D)
		min_filter = gl.LINEAR_MIPMAP_LINEAR
	}
	gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, min_filter)
	gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, filter)
	gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE)
	gl.TexParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE)
	gl.BindTexture(gl.TEXTURE_2D, 0)
	if pixels != nil {
		texture_noted(Gpu_Texture(tex), kind, width, height, min_filter != filter)
	}
	return Gpu_Texture(tex)
}

// gpu_texture_update replaces the whole contents of an .Rgba texture without
// mipmaps with `pixels` (`width` x `height`), for example the next frame of
// an animation.
gpu_texture_update :: proc(g: ^Gpu, tex: Gpu_Texture, width, height: i32, pixels: []u8) {
	if tex == 0 || len(pixels) < int(width) * int(height) * 4 {
		return
	}
	gl.BindTexture(gl.TEXTURE_2D, u32(tex))
	gl.PixelStorei(gl.UNPACK_ALIGNMENT, 1)
	gl.TexSubImage2D(
		gl.TEXTURE_2D,
		0,
		0,
		0,
		width,
		height,
		gl.RGBA,
		gl.UNSIGNED_BYTE,
		raw_data(pixels),
	)
	gl.BindTexture(gl.TEXTURE_2D, 0)
}

// gpu_texture_update_rows replaces rows y0 up to y1 of a texture of `kind` that
// is `width` pixels wide with `rows`.
gpu_texture_update_rows :: proc(
	g: ^Gpu,
	tex: Gpu_Texture,
	width, y0, y1: i32,
	rows: []u8,
	kind := Texture_Kind.Alpha,
) {
	gl.BindTexture(gl.TEXTURE_2D, u32(tex))
	gl.PixelStorei(gl.UNPACK_ALIGNMENT, 1)
	gl.TexSubImage2D(
		gl.TEXTURE_2D,
		0,
		0,
		y0,
		width,
		y1 - y0,
		gl.RED if kind == .Alpha else gl.RGBA,
		gl.UNSIGNED_BYTE,
		raw_data(rows),
	)
	gl.BindTexture(gl.TEXTURE_2D, 0)
}

gpu_native :: proc(g: ^Gpu) -> Gpu_Native {
	when platform.WEB {
		return {}
	} else {
		return {gl_get_proc = rawptr(glfw.GetProcAddress)}
	}
}

// gpu_texture_wrap makes a texture that somebody else created in our context
// drawable. `native` is the texture's name. The texture stays owned by its
// creator, and gpu_texture_unwrap forgets it again.
// gpu_texture_delete must not be used on it.
gpu_texture_wrap :: proc(g: ^Gpu, native: uintptr) -> Gpu_Texture {
	return Gpu_Texture(native)
}

gpu_texture_unwrap :: proc(g: ^Gpu, tex: ^Gpu_Texture) {
	tex^ = 0
}

// gpu_texture_delete deletes `tex`, if there is one, and sets it to 0.
gpu_texture_delete :: proc(g: ^Gpu, tex: ^Gpu_Texture) {
	if tex^ != 0 {
		texture_forgotten(tex^)
		name := u32(tex^)
		gl.DeleteTextures(1, &name)
	}
	tex^ = 0
}

// gpu_timing would turn measuring the GPU's time per frame on; this backend
// doesn't measure it (see gpu_d3d11.odin).
gpu_timing :: proc(g: ^Gpu, on: bool) {}

// gpu_frame_time returns the GPU's time for a recent frame, which this backend
// doesn't measure.
gpu_frame_time :: proc(g: ^Gpu) -> (d: time.Duration, ok: bool) {
	return
}
