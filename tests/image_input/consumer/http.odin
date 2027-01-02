package main

import "core:fmt"
import "core:mem"
import "../../../agent"
import ht "../../../httpturn"
import "../../../process"

Http_Peer :: struct {
	response: string,
	expected_size: int,
	expected_hash: [32]u8,
	sends: int,
	matches: bool,
}

http_send :: proc(ctx: rawptr, req: ht.Request, _: ht.Control, rx: ht.Receiver) -> ht.Send_Result {
	p := (^Http_Peer)(ctx)
	p.sends += 1
	p.matches = len(req.body) == p.expected_size && sha256(string(req.body)) == p.expected_hash
	if !rx.head(rx.ctx, 200) || !rx.bytes(rx.ctx, transmute([]u8)p.response) {
		return {end = .Failure, possible_write = true}
	}
	return {end = .Eof, possible_write = true}
}

HTTP_BASES := [4]string{"https://api.openai.com/v1", "https://api.anthropic.com/v1", "https://generativelanguage.googleapis.com/v1beta", "https://openrouter.ai/api/v1"}
HTTP_VENDORS := [4]agent.Vendor{.OpenAi, .Anthropic, .Gemini, .OpenRouter}
HTTP_REPLIES := [4]string{
	"data: {\"type\":\"response.created\",\"response\":{\"id\":\"r\",\"status\":\"in_progress\"}}\n\n" +
	"data: {\"type\":\"response.output_text.delta\",\"delta\":\"done\"}\n\n" +
	"data: {\"type\":\"response.completed\",\"response\":{\"id\":\"r\",\"status\":\"completed\"}}\n\n",
	"data: {\"type\":\"message_start\",\"message\":{\"id\":\"m\"}}\n\n" +
	"data: {\"type\":\"content_block_delta\",\"delta\":{\"type\":\"text_delta\",\"text\":\"done\"}}\n\n" +
	"data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"}}\n\n" +
	"data: {\"type\":\"message_stop\"}\n\n",
	"data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"done\"}]},\"finishReason\":\"STOP\"}]}\n\n",
	"data: {\"choices\":[{\"delta\":{\"content\":\"done\"},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n",
}

http_execute :: proc(slot: int, input: agent.Turn_Input, expected_body: string) -> (kind: agent.Error_Kind, sends: int, matches: bool, peak: i64, ms: u64) {
	peer := Http_Peer{response = HTTP_REPLIES[slot], expected_size = len(expected_body), expected_hash = sha256(expected_body)}
	vendor := HTTP_VENDORS[slot]
	o := ht.Options{
		vendor = vendor,
		operation = .Turn,
		grant = {vendor = vendor, provider = agent.vendor_info(vendor).id, base = HTTP_BASES[slot], class = .Public, revoked = proc(_: rawptr) -> bool { return false }},
		// lifetime: http_execute owns the synthetic peer until synchronous send returns.
		transport = {ctx = &peer, send = http_send},
		clock = {now_ms = proc(_: rawptr) -> u64 { return 1000 }},
		deadline_ms = 5000,
	}
	config := agent.default_config(vendor)
	config.accept_unproven_limits = config.vendor == .CursorApi
	config.model = "example"
	tracker: mem.Tracking_Allocator
	mem.tracking_allocator_init(&tracker, context.allocator)
	defer mem.tracking_allocator_destroy(&tracker)
	a := mem.tracking_allocator(&tracker)
	start := process.now_ms()
	out := agent.run_turn(ht.driver(&o), config, input, {}, {}, a)
	elapsed := process.now_ms() - start
	defer agent.free_outcome(&out, a)
	return out.err.kind, peer.sends, peer.matches, tracker.peak_memory_allocated, elapsed
}

http_body :: proc(slot: int, images: []agent.Image_Input) -> string {
	pieces: [32]string
	n := 1
	prefixes := [4]string{
		`{"input":[{"content":[{"text":"hi","type":"input_text"}`,
		`{"max_tokens":4096,"messages":[{"content":[{"text":"hi","type":"text"}`,
		`{"contents":[{"parts":[{"text":"hi"}`,
		`{"messages":[{"content":[{"text":"hi","type":"text"}`,
	}
	suffixes := [4]string{
		`],"role":"user"}],"model":"example","stream":true}`,
		`],"role":"user"}],"model":"example","stream":true}`,
		`],"role":"user"}]}`,
		`],"role":"user"}],"model":"example","stream":true,"stream_options":{"include_usage":true},"usage":{"include":true}}`,
	}
	pieces[0] = prefixes[slot]
	for img in images {
		switch slot {
		case 0:
			pieces[n] = path(`,{"image_url":"data:`, img.mime_type, `;base64,`)
			pieces[n+1], pieces[n+2] = img.data_base64, `","type":"input_image"}`
		case 1:
			pieces[n] = `,{"source":{"data":"`
			pieces[n+1], pieces[n+2] = img.data_base64, path(`","media_type":"`, img.mime_type, `","type":"base64"},"type":"image"}`)
		case 2:
			pieces[n] = `,{"inlineData":{"data":"`
			pieces[n+1], pieces[n+2] = img.data_base64, path(`","mimeType":"`, img.mime_type, `"}}`)
		case 3:
			pieces[n] = path(`,{"image_url":{"url":"data:`, img.mime_type, `;base64,`)
			pieces[n+1], pieces[n+2] = img.data_base64, `"},"type":"image_url"}`
		}
		n += 3
	}
	pieces[n] = suffixes[slot]
	return path(..pieces[:n+1])
}

http_small :: proc() {
	for slot in 0..<len(HTTP_VENDORS) {
		for images in ([2][]agent.Image_Input{nil, SMALL[:]}) {
			kind, sent, matches, _, _ := http_execute(slot, {prompt = "hi", images = images}, http_body(slot, images))
			expect(kind == .None && sent == 1 && matches, fmt.tprintf("httpturn %v bytes", HTTP_VENDORS[slot]))
		}
	}
	data, err := make([]u8, 10_000_001, context.temp_allocator)
	assert(err == nil)
	// The length check takes precedence over the invalid bytes.
	for img in ([2]agent.Image_Input{{mime_type = "image/avif", data_base64 = "QUJD"}, {mime_type = "image/png", data_base64 = string(data)}}) {
		batch := [1]agent.Image_Input{img}
		kind, sent, _, _, _ := http_execute(1, {prompt = "hi", images = batch[:]}, "")
		expect(kind == .InvalidParams && sent == 0, "httpturn anthropic refused")
	}
	over: [21]agent.Image_Input
	for &img in over { img = SMALL[0] }
	kind, sent, _, _, _ := http_execute(0, {prompt = "hi", images = over[:]}, "")
	expect(kind == .InvalidParams && sent == 0, "httpturn count refused")
}

http_large :: proc(images: []agent.Image_Input) {
	encoded := len(images) * len(images[0].data_base64)
	for slot in 0..<len(HTTP_VENDORS) {
		body := http_body(slot, images)
		kind, sent, matches, peak, ms := http_execute(slot, {prompt = "hi", images = images}, body)
		fmt.printfln("httpturn/%v: images=%d encoded=%d frame=%d peak=%d time_ms=%d", HTTP_VENDORS[slot], len(images), encoded, len(body), peak, ms)
		expect(kind == .None && sent == 1 && matches && peak <= i64(encoded + LARGE_ALLOWANCE), "httpturn large")
		free_all(context.temp_allocator)
	}
}
