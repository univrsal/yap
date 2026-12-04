#+build !wasi
package client

import log "common:wlog"
import "core:os"

// Writes the bench summary for -bench_out (ui_profile.odin).
profile_write_out :: proc(path, json: string) {
	if err := os.write_entire_file(path, transmute([]u8)json); err != nil {
		log.errorf("profile: could not write %s: %v", path, err)
	} else {
		log.infof("profile: wrote %s", path)
	}
}
