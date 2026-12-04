#+build !wasi
// The window and input, as used by the client.
//
// A desktop build uses GLFW itself. A web build uses the GLFW implementation
// that emscripten provides on top of a canvas, which is linked in like any
// other C library rather than imported as a module. vendor:glfw can't be used
// there, so the same entry points are declared by hand instead (see
// wglfw_web.odin).
//
// The client imports this package under the name `glfw`, so the calls are the
// same on both. Only what the client uses is declared here.
package wglfw

import glfw "vendor:glfw"

WindowHandle :: glfw.WindowHandle
MonitorHandle :: glfw.MonitorHandle
CursorHandle :: glfw.CursorHandle
Image :: glfw.Image

Init :: glfw.Init
Terminate :: glfw.Terminate
CreateWindow :: glfw.CreateWindow
DestroyWindow :: glfw.DestroyWindow
MakeContextCurrent :: glfw.MakeContextCurrent
SwapBuffers :: glfw.SwapBuffers
SwapInterval :: glfw.SwapInterval
GetProcAddress :: glfw.GetProcAddress
WaitEventsTimeout :: glfw.WaitEventsTimeout
PostEmptyEvent :: glfw.PostEmptyEvent
WindowShouldClose :: glfw.WindowShouldClose
SetWindowShouldClose :: glfw.SetWindowShouldClose
WindowHint :: glfw.WindowHint
WindowHintString :: glfw.WindowHintString
SetWindowSizeLimits :: glfw.SetWindowSizeLimits
SetWindowIcon :: glfw.SetWindowIcon
SetWindowSize :: glfw.SetWindowSize
GetWindowSize :: glfw.GetWindowSize
GetFramebufferSize :: glfw.GetFramebufferSize
GetWindowContentScale :: glfw.GetWindowContentScale
GetCursorPos :: glfw.GetCursorPos
GetClipboardString :: glfw.GetClipboardString
SetClipboardString :: glfw.SetClipboardString
CreateStandardCursor :: glfw.CreateStandardCursor
SetCursor :: glfw.SetCursor
RequestWindowAttention :: glfw.RequestWindowAttention
RestoreWindow :: glfw.RestoreWindow
FocusWindow :: glfw.FocusWindow
SetWindowTitle :: glfw.SetWindowTitle
GetPlatform :: glfw.GetPlatform
GetPrimaryMonitor :: glfw.GetPrimaryMonitor
GetVideoMode :: glfw.GetVideoMode
GetMonitors :: glfw.GetMonitors
GetMonitorWorkarea :: glfw.GetMonitorWorkarea
GetWindowPos :: glfw.GetWindowPos
gl_set_proc_address :: glfw.gl_set_proc_address
SetErrorCallback :: glfw.SetErrorCallback
SetKeyCallback :: glfw.SetKeyCallback
SetCharCallback :: glfw.SetCharCallback
SetCursorPosCallback :: glfw.SetCursorPosCallback
SetCursorEnterCallback :: glfw.SetCursorEnterCallback
SetMouseButtonCallback :: glfw.SetMouseButtonCallback
SetScrollCallback :: glfw.SetScrollCallback
SetWindowPosCallback :: glfw.SetWindowPosCallback
SetWindowSizeCallback :: glfw.SetWindowSizeCallback
SetWindowMaximizeCallback :: glfw.SetWindowMaximizeCallback
SetDropCallback :: glfw.SetDropCallback
SetWindowIconifyCallback :: glfw.SetWindowIconifyCallback
SetWindowFocusCallback :: glfw.SetWindowFocusCallback
SetWindowRefreshCallback :: glfw.SetWindowRefreshCallback

CLIENT_API :: glfw.CLIENT_API
NO_API :: glfw.NO_API
CONTEXT_VERSION_MAJOR :: glfw.CONTEXT_VERSION_MAJOR
CONTEXT_VERSION_MINOR :: glfw.CONTEXT_VERSION_MINOR
OPENGL_PROFILE :: glfw.OPENGL_PROFILE
OPENGL_CORE_PROFILE :: glfw.OPENGL_CORE_PROFILE
OPENGL_FORWARD_COMPAT :: glfw.OPENGL_FORWARD_COMPAT
WAYLAND_APP_ID :: glfw.WAYLAND_APP_ID
X11_CLASS_NAME :: glfw.X11_CLASS_NAME
X11_INSTANCE_NAME :: glfw.X11_INSTANCE_NAME
SCALE_TO_MONITOR :: glfw.SCALE_TO_MONITOR
VISIBLE :: glfw.VISIBLE
MAXIMIZED :: glfw.MAXIMIZED
POSITION_X :: glfw.POSITION_X
POSITION_Y :: glfw.POSITION_Y
ANY_POSITION :: min(i32) // glfw.ANY_POSITION (0x80000000), as the c.int that WindowHint takes
ALPHA_BITS :: glfw.ALPHA_BITS
DONT_CARE :: glfw.DONT_CARE
PRESS :: glfw.PRESS
RELEASE :: glfw.RELEASE
REPEAT :: glfw.REPEAT
MOD_SHIFT :: glfw.MOD_SHIFT
MOD_CONTROL :: glfw.MOD_CONTROL
MOD_ALT :: glfw.MOD_ALT
MOD_SUPER :: glfw.MOD_SUPER
MOUSE_BUTTON_LEFT :: glfw.MOUSE_BUTTON_LEFT
MOUSE_BUTTON_RIGHT :: glfw.MOUSE_BUTTON_RIGHT
MOUSE_BUTTON_MIDDLE :: glfw.MOUSE_BUTTON_MIDDLE
HAND_CURSOR :: glfw.HAND_CURSOR
IBEAM_CURSOR :: glfw.IBEAM_CURSOR
RESIZE_EW_CURSOR :: glfw.RESIZE_EW_CURSOR
RESIZE_NS_CURSOR :: glfw.RESIZE_NS_CURSOR
RESIZE_NWSE_CURSOR :: glfw.RESIZE_NWSE_CURSOR
RESIZE_NESW_CURSOR :: glfw.RESIZE_NESW_CURSOR
PLATFORM_WAYLAND :: glfw.PLATFORM_WAYLAND
PLATFORM_X11 :: glfw.PLATFORM_X11
KEY_A :: glfw.KEY_A
KEY_B :: glfw.KEY_B
KEY_E :: glfw.KEY_E
KEY_I :: glfw.KEY_I
KEY_U :: glfw.KEY_U
KEY_BACKSPACE :: glfw.KEY_BACKSPACE
KEY_C :: glfw.KEY_C
KEY_DELETE :: glfw.KEY_DELETE
KEY_END :: glfw.KEY_END
KEY_ENTER :: glfw.KEY_ENTER
KEY_ESCAPE :: glfw.KEY_ESCAPE
KEY_HOME :: glfw.KEY_HOME
KEY_PAGE_UP :: glfw.KEY_PAGE_UP
KEY_PAGE_DOWN :: glfw.KEY_PAGE_DOWN
KEY_KP_ENTER :: glfw.KEY_KP_ENTER
KEY_K :: glfw.KEY_K
KEY_SPACE :: glfw.KEY_SPACE
KEY_F6 :: glfw.KEY_F6
KEY_LEFT :: glfw.KEY_LEFT
KEY_LEFT_ALT :: glfw.KEY_LEFT_ALT
KEY_LEFT_CONTROL :: glfw.KEY_LEFT_CONTROL
KEY_LEFT_SHIFT :: glfw.KEY_LEFT_SHIFT
KEY_RIGHT :: glfw.KEY_RIGHT
KEY_UP :: glfw.KEY_UP
KEY_DOWN :: glfw.KEY_DOWN
KEY_TAB :: glfw.KEY_TAB
KEY_RIGHT_ALT :: glfw.KEY_RIGHT_ALT
KEY_RIGHT_CONTROL :: glfw.KEY_RIGHT_CONTROL
KEY_RIGHT_SHIFT :: glfw.KEY_RIGHT_SHIFT
KEY_V :: glfw.KEY_V
KEY_X :: glfw.KEY_X
KEY_Y :: glfw.KEY_Y
KEY_Z :: glfw.KEY_Z

// LayoutKey is the letter that a key types in the keyboard's layout, as a
// key code, so shortcuts follow the letters on the keys (Ctrl+Z is the key
// that says Z, wherever a layout puts it) instead of where a US keyboard has
// them. A key that types no Latin letter (another script's, say) keeps its
// own code, so its shortcuts still work.
LayoutKey :: proc "contextless" (key, scancode: i32) -> i32 {
	if key < KEY_A || key > KEY_Z {
		return key
	}
	name := glfw.GetKeyName(key, scancode)
	if len(name) == 1 && name[0] >= 'a' && name[0] <= 'z' {
		return i32(name[0] - 'a' + 'A')
	}
	if len(name) == 1 && name[0] >= 'A' && name[0] <= 'Z' {
		return i32(name[0])
	}
	return key
}

// WindowFocused reports whether the window has the keyboard focus.
WindowFocused :: proc "contextless" (window: WindowHandle) -> bool {
	return glfw.GetWindowAttrib(window, glfw.FOCUSED) != 0
}

// WindowMaximized reports whether the window is maximized.
WindowMaximized :: proc "contextless" (window: WindowHandle) -> bool {
	return glfw.GetWindowAttrib(window, glfw.MAXIMIZED) != 0
}

// WindowIconified reports whether the window is minimized.
WindowIconified :: proc "contextless" (window: WindowHandle) -> bool {
	return glfw.GetWindowAttrib(window, glfw.ICONIFIED) != 0
}

// Wayland only (nil elsewhere): GLFW's Wayland connection, which the clipboard
// needs in order to read anything (see clipboard_init).
GetWaylandDisplay :: proc "contextless" () -> rawptr {
	when ODIN_OS == .Linux {
		return glfw.GetWaylandDisplay()
	} else {
		return nil
	}
}

// Wayland only (nil elsewhere): the window's surface, which a drag over it
// names (see drag_frame).
GetWaylandWindow :: proc "contextless" (window: WindowHandle) -> rawptr {
	when ODIN_OS == .Linux {
		return glfw.GetWaylandWindow(window)
	} else {
		return nil
	}
}

// X11 on Linux only (nil elsewhere): GLFW's X11 connection, used to ask how
// long ago the last input was (client:idle).
GetX11Display :: proc "contextless" () -> rawptr {
	when ODIN_OS == .Linux {
		return glfw.GetX11Display()
	} else {
		return nil
	}
}

// Windows only: the native window, for Direct3D to draw into
// (render/gpu_d3d11.odin).
when ODIN_OS == .Windows {
	GetWin32Window :: glfw.GetWin32Window
}

// macOS only: the window's view, for Metal to draw into (render/gpu_metal.odin),
// and the framebuffer size callback, which is used to redraw the window while
// it is being resized.
when ODIN_OS == .Darwin {
	GetCocoaView :: glfw.GetCocoaView
	SetFramebufferSizeCallback :: glfw.SetFramebufferSizeCallback
}
