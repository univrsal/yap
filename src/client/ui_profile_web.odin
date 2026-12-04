#+build wasi
package client

// The web build has no files to write the bench summary to, and os's file
// writes would need WASI's path_open, which Emscripten does not provide.
// -bench_out is a native flag, so this is never reached.
profile_write_out :: proc(path, json: string) {}
