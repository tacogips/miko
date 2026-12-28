package agent

import "core:testing"

@(test)
image_validation :: proc(t: ^testing.T) {
	limits := default_image_limits()
	limits.count, limits.each, limits.total = 2, 8, 12
	good := Image_Input{mime_type = "image/png", data_base64 = "QUJDQUI="}
	other := Image_Input{mime_type = "image/jpeg", data_base64 = "QQ=="}
	testing.expect_value(t, check_images({good, other}, limits, "").kind, Error_Kind.None)
	testing.expect_value(t, check_images({good, other, good}, limits, "").message, "too many images")
	testing.expect_value(t, check_images({good, good}, limits, "").message, "images exceed the total size limit")
	testing.expect_value(t, check_images({{mime_type = "image/png", data_base64 = "!!!!!!!!?"}}, limits, "").message, "image exceeds the size limit")
	testing.expect_value(t, check_images({{mime_type = "image/png", data_base64 = "Q=JD"}}, limits, "").message, "invalid base64 image data")
	testing.expect_value(t, check_images({{mime_type = "image/avif", data_base64 = "QUJD"}}, limits, "").message, "image type is not supported")

	local := Image_Input{mime_type = "image/png", local_path = "/work/a.png"}
	testing.expect_value(t, check_images({local}, limits, "/work").message, "local image paths are not accepted")
	limits.path_ok = proc(path, root: string) -> bool { return path == "/work/a.png" && root == "/work" }
	testing.expect_value(t, check_images({local}, limits, "/work").kind, Error_Kind.None)
	testing.expect_value(t, check_images({local}, limits, "/other").message, "image path must be inside the workspace")
}

@(test)
image_base64_and_mime :: proc(t: ^testing.T) {
	for s in ([?]string{"QUJD", "QUI=", "QQ==", "AAAA////"}) { testing.expect(t, valid_base64(s)) }
	for s in ([?]string{"", "=", "==", "===", "A===", "AA=A", "QUJ", "QQ=", "QU=D", "Q===", "QUJD=", "QU-D", "QU D", "QU JD", "=QUJ"}) {
		testing.expectf(t, !valid_base64(s), "invalid %q", s)
	}
	alphabet := "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
	for at in 0..<4 {
		for value in 0..<256 {
			quartet := [4]u8{'A', 'A', 'A', 'A'}
			quartet[at] = u8(value)
			valid := at == 3 && value == '='
			for c in transmute([]u8)alphabet { valid ||= c == u8(value) }
			testing.expect_value(t, valid_base64(string(quartet[:])), valid)
		}
	}
	for s in ([?]string{"image/png", "image/svg+xml"}) { testing.expect(t, valid_image_type(s)) }
	for s in ([?]string{"image/PNG", "image/", "image", "text/png", "/png", "a/b/c", "image/png;x"}) {
		testing.expectf(t, !valid_image_type(s), "invalid %q", s)
	}
	long: [128]u8
	copy(long[:], "image/")
	for &c in long[6:] { c = 'a' }
	testing.expect(t, valid_image_type(string(long[:127])))
	testing.expect(t, !valid_image_type(string(long[:])))
}

@(test)
image_preflight :: proc(t: ^testing.T) {
	script: Script
	d := scripted_driver(&script)
	config := default_config(.ClaudeCode)
	testing.expect_value(t, image_support(d, config).answer, Image_Answer.Unknown)
	input := Turn_Input{images = {{mime_type = "image/png", data_base64 = "QUJD"}}}
	d.images = proc(_: rawptr, _: Session_Config) -> Image_Support {
		return {answer = .No, reason = "images refused"}
	}
	denied := run_turn(d, config, input, {}, {}, context.allocator)
	defer free_outcome(&denied, context.allocator)
	testing.expect_value(t, denied.err.kind, Error_Kind.UnsupportedCapability)
	testing.expect_value(t, script.opens, 0)
	d.images = proc(_: rawptr, _: Session_Config) -> Image_Support {
		return {limits = default_image_limits()}
	}
	bad := Turn_Input{images = {{mime_type = "image/png", data_base64 = "?"}}}
	invalid := run_turn(d, config, bad, {}, {}, context.allocator)
	defer free_outcome(&invalid, context.allocator)
	testing.expect_value(t, invalid.err.kind, Error_Kind.InvalidParams)
	testing.expect_value(t, script.opens, 0)
	unknown := run_turn(d, config, input, {}, {}, context.allocator)
	defer free_outcome(&unknown, context.allocator)
	testing.expect_value(t, script.opens, 1)
}
