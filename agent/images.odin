package agent

// The one rule for image input. A driver states what it can take as an
// Image_Support value; the same value is the answer to a caller and the limits
// that check_images enforces, so the two cannot differ.

Image_Format :: enum u8 {
	Png,
	Jpeg,
	Webp,
	Gif,
}

// The zero value is neither a permission nor a refusal.
Image_Answer :: enum u8 {
	Unknown, // only the agent can tell, once it is running
	No,
	Yes,
}

// Sizes count base64 characters, which is what travels.
IMAGE_COUNT_LIMIT :: 20
IMAGE_EACH_LIMIT :: 10_000_000
IMAGE_TOTAL_LIMIT :: 56 * 1024 * 1024
IMAGE_ECHO_LIMIT :: 4 * IMAGE_TOTAL_LIMIT

Image_Limits :: struct {
	formats:     bit_set[Image_Format],
	other_types: bool, // further image/... types are passed on, unjudged
	count:       int,
	each, total: u64, // the total of codex and httpturn is shared with the text
	path_ok:     proc(path, root: string) -> bool, // nil: local paths are refused
}

Image_Support :: struct {
	answer: Image_Answer,
	limits: Image_Limits, // for .Unknown: what applies if the agent accepts
	reason: string, // static text for .No and .Unknown
}

Images_Proc :: #type proc(ctx: rawptr, config: Session_Config) -> Image_Support

Image_Request_Check_Proc :: #type proc(ctx: rawptr, config: Session_Config, input: Turn_Input) -> Agent_Error

ALL_IMAGE_FORMATS :: bit_set[Image_Format]{.Png, .Jpeg, .Webp, .Gif}

// The limits of a driver that has no narrower ones of its own.
default_image_limits :: proc() -> Image_Limits {
	return {formats = ALL_IMAGE_FORMATS, count = IMAGE_COUNT_LIMIT, each = IMAGE_EACH_LIMIT, total = IMAGE_TOTAL_LIMIT}
}

// image_support asks a driver before a turn. It starts nothing.
image_support :: proc(d: Driver, config: Session_Config) -> Image_Support {
	if d.images == nil {
		return {reason = "the driver does not state image support"}
	}
	return d.images(d.ctx, config)
}

image_format :: proc(mime: string) -> (f: Image_Format, known: bool) {
	switch mime {
	case "image/png":
		return .Png, true
	case "image/jpeg":
		return .Jpeg, true
	case "image/webp":
		return .Webp, true
	case "image/gif":
		return .Gif, true
	}
	return .Png, false
}

// valid_image_type: "image/" and 1 to 121 bytes of a-z 0-9 + . -, so an accepted
// type needs no escaping in JSON or in a data URL.
valid_image_type :: proc(m: string) -> bool {
	if len(m) < 7 || len(m) > 127 || m[:6] != "image/" {
		return false
	}
	for i in 6 ..< len(m) {
		switch m[i] {
		case 'a' ..= 'z', '0' ..= '9', '+', '.', '-':
		case:
			return false
		}
	}
	return true
}

// 1 for a byte outside the standard base64 alphabet. A table, because the check
// reads tens of megabytes and must stay cheap in an unoptimized build.
@(private = "file")
not_base64 := base64_table()

@(private = "file")
base64_table :: proc "contextless" () -> (t: [256]u8) {
	for i in 0 ..< 256 {
		c := u8(i)
		ok := (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '+' || c == '/'
		t[i] = 0 if ok else 1
	}
	return
}

// valid_base64: nonempty padded RFC 4648 in the standard alphabet, no whitespace.
valid_base64 :: proc(s: string) -> bool {
	n := len(s)
	if n == 0 || n % 4 != 0 {
		return false
	}
	end := n
	if s[n - 1] == '=' {
		end = n - 2 if s[n - 2] == '=' else n - 1
	}
	bad: u8
	for c in transmute([]u8)s[:end] {
		bad |= not_base64[c]
	}
	return bad == 0
}

// check_images is the only validation of image input. root is the workspace a
// local path must stay in. It allocates nothing and no message holds input.
// Every length is judged before any image data is read.
check_images :: proc(images: []Image_Input, l: Image_Limits, root: string) -> Agent_Error {
	refuse :: proc(message: string) -> Agent_Error {
		return {kind = .InvalidParams, message = message}
	}
	if len(images) > l.count {
		return refuse("too many images")
	}
	total: u64
	for img in images {
		format, known := image_format(img.mime_type)
		if known ? format not_in l.formats : !l.other_types || !valid_image_type(img.mime_type) {
			return refuse("image type is not supported")
		}
		if img.local_path != "" {
			if l.path_ok == nil {
				return refuse("local image paths are not accepted")
			}
			if !l.path_ok(img.local_path, root) {
				return refuse("image path must be inside the workspace")
			}
			continue
		}
		n := u64(len(img.data_base64))
		if n > l.each {
			return refuse("image exceeds the size limit")
		}
		if n > l.total - total {
			return refuse("images exceed the total size limit")
		}
		total += n
	}
	for img in images {
		if img.local_path == "" && !valid_base64(img.data_base64) {
			return refuse("invalid base64 image data")
		}
	}
	return {}
}
