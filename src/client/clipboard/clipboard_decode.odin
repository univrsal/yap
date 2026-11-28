package clipboard

import stbi "client:wstbi"
import "common:imagekind"
import log "common:wlog"
import "core:encoding/endian"
import "core:image/qoi"

// decode turns PNG, JPEG, BMP, GIF, WebP or QOI data into RGBA pixels, and
// refuses other formats that stb_image would read (see
// imagekind.stbi_readable). It
// refuses images with more than MAX_PIXELS before decoding them. (A server's
// sheet of emoji is sent as QOI, which core Odin can write but stb_image
// can't read. stb_image can't read WebP either; libwebp is used for that,
// see webp_decode.odin.)
decode :: proc(data: []u8, allocator := context.allocator) -> (img: Image, err: Error) {
	if len(data) == 0 || len(data) > MAX_DATA_SIZE {
		return {}, .Decode_Failed if len(data) == 0 else .Too_Large
	}
	if is_qoi(data) {
		return decode_qoi(data, allocator)
	}
	if imagekind.is_webp(data) {
		return decode_webp(data, allocator)
	}
	if !imagekind.stbi_readable(data) {
		// Not stb_image's other formats (PSD, TGA, HDR, PIC, PNM): nobody sends
		// those, and their loaders aren't worth the risk.
		log.debugf("clipboard: not a picture format the client reads")
		return {}, .Decode_Failed
	}
	w, h, comp: i32
	if stbi.info_from_memory(raw_data(data), i32(len(data)), &w, &h, &comp) == 0 {
		log.debugf("clipboard: can't decode the image: %s", stbi.failure_reason())
		return {}, .Decode_Failed
	}
	if w <= 0 || h <= 0 || i64(w) * i64(h) > MAX_PIXELS {
		log.debugf("clipboard: image is %dx%d, over the limit", w, h)
		return {}, .Too_Large
	}
	pixels := stbi.load_from_memory(raw_data(data), i32(len(data)), &w, &h, &comp, 4)
	if pixels == nil {
		log.debugf("clipboard: can't decode the image: %s", stbi.failure_reason())
		return {}, .Decode_Failed
	}
	defer stbi.image_free(pixels)
	n := int(w) * int(h) * 4
	img = {
		width  = int(w),
		height = int(h),
		pixels = make([]u8, n, allocator),
	}
	copy(img.pixels, pixels[:n])
	// stb_image leaves a JPEG as it is stored. A browser shows it turned as its
	// EXIF orientation says, and so does the thumbnail the server made of it.
	if imagekind.is_jpeg(data) {
		turn := imagekind.jpeg_orientation(data[:min(len(data), 80 * 1024)])
		if turn > 1 {
			turned, tw, th := imagekind.orient_rgba(
				img.pixels,
				img.width,
				img.height,
				turn,
				allocator,
			)
			delete(img.pixels, allocator)
			img = {
				width  = tw,
				height = th,
				pixels = turned,
			}
		}
	}
	return img, .None
}

// is_qoi returns whether `data` is a QOI picture, which decode handles
// itself. (A web build hands everything else to the browser.)
is_qoi :: proc(data: []u8) -> bool {
	return len(data) > 14 && string(data[:4]) == "qoif"
}

@(private = "file")
decode_qoi :: proc(data: []u8, allocator := context.allocator) -> (img: Image, err: Error) {
	w := endian.unchecked_get_u32be(data[4:])
	h := endian.unchecked_get_u32be(data[8:])
	if w == 0 || h == 0 || i64(w) * i64(h) > MAX_PIXELS {
		return {}, .Too_Large
	}
	// Decode with the caller's allocator and keep the pixel buffer as it is: the
	// temp allocator would hold a second copy (8.8 MB for an emoji sheet) until
	// its next free_all, which a decode worker never does for long.
	q, qerr := qoi.load_from_bytes(data, {.alpha_add_if_missing}, allocator)
	if qerr != nil || q == nil || q.channels != 4 || q.depth != 8 {
		log.debugf("clipboard: can't decode the QOI: %v", qerr)
		if q != nil {
			context.allocator = allocator
			qoi.destroy(q)
		}
		return {}, .Decode_Failed
	}
	pixels := q.pixels[:]
	img = {
		width  = q.width,
		height = q.height,
		pixels = pixels,
	}
	// The pixels now belong to the caller; release only the struct around them.
	free(q, allocator)
	return img, .None
}
