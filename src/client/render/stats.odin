package render

import "core:time"

// Counters for the frame being drawn, for profiling (see
// docs/design/render-perf.md). render() resets them at the start of each frame
// and fills them in as it goes. They cost a few increments per command.

// Why a batch of quads was sent to the GPU.
Flush_Reason :: enum {
	Texture, // the next quad uses another texture (or kind)
	Clip, // a clip command changes the scissor
	Full, // MAX_QUADS were pending
	End, // the end of the frame
}

Frame_Stats :: struct {
	cmd_text:       int,
	cmd_rect:       int,
	cmd_icon:       int,
	cmd_clip:       int,
	cmd_bytes:      int, // the size of microui's command list
	quads:          int,
	draws:          int, // draw calls (gpu_draw)
	flushes:        [Flush_Reason]int, // draw calls by why they were made
	atlas_uploads:  int, // glyph atlas updates and texture builds during the frame
	// The time spent in gpu_draw: uploading vertices and issuing the draw.
	submit:         time.Duration,
}
