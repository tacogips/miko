package agent

import "core:strings"
import "core:testing"

// The oracle reads only the operation sequence: started is the number of
// distinct IDs mentioned, and the first end of each ID decides its outcome.
@(private = "file")
Op :: struct {
	id:      int,
	is_end:  bool,
	success: bool,
}

@(private = "file")
OPS := [6]Op{{0, false, false}, {0, true, true}, {0, true, false}, {1, false, false}, {1, true, true}, {1, true, false}}

@(private = "file")
check_sequence :: proc(t: ^testing.T, seq: []int) -> bool {
	ids := [2]string{"a", "b"}
	l: Tool_Ledger
	tool_ledger_init(&l, context.allocator)
	defer tool_ledger_destroy(&l)
	seen, ended: [2]bool
	finished, failed: u32
	for o in seq {
		op := OPS[o]
		want := Tool_Change.None
		if op.is_end {
			if !ended[op.id] {
				ended[op.id] = true
				seen[op.id] = true
				want = .Finished if op.success else .Failed
				if op.success {
					finished += 1
				} else {
					failed += 1
				}
			}
			_, got, status := tool_ledger_end(&l, ids[op.id], .Read, op.success)
			if got != want || status != .Ok {
				testing.expectf(t, false, "%v: end change %v/%v, want %v", seq, got, status, want)
				return false
			}
		} else {
			if !seen[op.id] {
				seen[op.id] = true
				want = .Started
			}
			got, status := tool_ledger_start(&l, ids[op.id], .Read)
			if got != want || status != .Ok {
				testing.expectf(t, false, "%v: start change %v/%v, want %v", seq, got, status, want)
				return false
			}
		}
	}
	started: u32
	for s in seen {
		if s {
			started += 1
		}
	}
	want_counts := Tool_Counts{started = started, finished = finished, failed = failed}
	if l.counts != want_counts {
		testing.expectf(t, false, "%v: counts %v, want %v", seq, l.counts, want_counts)
		return false
	}
	return true
}

@(test)
test_tool_ledger_exhaustive :: proc(t: ^testing.T) {
	checked := 0
	seq: [6]int
	total := 1
	for n in 0 ..= 6 {
		for code in 0 ..< total {
			c := code
			for i in 0 ..< n {
				seq[i] = c % 6
				c /= 6
			}
			if !check_sequence(t, seq[:n]) {
				return
			}
			checked += 1
		}
		total *= 6
	}
	testing.expect_value(t, checked, 55987)
}

@(test)
test_tool_ledger_limits :: proc(t: ^testing.T) {
	l: Tool_Ledger
	tool_ledger_init(&l, context.allocator)
	defer tool_ledger_destroy(&l)
	_, st := tool_ledger_start(&l, "", .Other)
	testing.expect_value(t, st, Tool_Status.Bad_Id)
	_, st = tool_ledger_start(&l, strings.repeat("x", 257, context.temp_allocator), .Other)
	testing.expect_value(t, st, Tool_Status.Bad_Id)
	_, _, st = tool_ledger_end(&l, "", .Other, true)
	testing.expect_value(t, st, Tool_Status.Bad_Id)
	_, st = tool_ledger_start(&l, strings.repeat("x", 256, context.temp_allocator), .Other)
	testing.expect_value(t, st, Tool_Status.Ok)
	for i in 1 ..< 4096 {
		buf: [8]u8
		id := [?]u8{u8('A' + i / 676 % 26), u8('A' + i / 26 % 26), u8('A' + i % 26)}
		copy(buf[:], id[:])
		_, st = tool_ledger_start(&l, string(buf[:3]), .Other)
		if st != .Ok {
			testing.expectf(t, false, "entry %d: %v", i, st)
			return
		}
	}
	testing.expect_value(t, l.counts.started, u32(4096))
	_, st = tool_ledger_start(&l, "one-more", .Other)
	testing.expect_value(t, st, Tool_Status.Limit)
	_, _, st = tool_ledger_end(&l, "one-more", .Other, true)
	testing.expect_value(t, st, Tool_Status.Limit)
	testing.expect_value(t, l.counts, Tool_Counts{started = 4096})
	for _ in 0 ..< 4096 {
		if tool_ledger_deny(&l) != .Ok {
			testing.expect(t, false, "denial within the limit refused")
			return
		}
	}
	testing.expect_value(t, tool_ledger_deny(&l), Tool_Status.Limit)
	testing.expect_value(t, l.counts.denied, u32(4096))
}

@(test)
test_tool_ledger_kind_of_the_start_wins :: proc(t: ^testing.T) {
	l: Tool_Ledger
	tool_ledger_init(&l, context.allocator)
	defer tool_ledger_destroy(&l)
	tool_ledger_start(&l, "a", .Edit)
	kind, change, _ := tool_ledger_end(&l, "a", .Other, true)
	testing.expect_value(t, kind, Tool_Kind.Edit)
	testing.expect_value(t, change, Tool_Change.Finished)
	testing.expect_value(t, tool_text(kind, change), "tool finished: edit")
	testing.expect_value(t, tool_text(.Execute, .Started), "tool started: execute")
	testing.expect_value(t, tool_text(.Search, .Failed), "tool failed: search")
	testing.expect_value(t, tool_text(.Read, .None), "")
}

@(test)
test_tool_ledger_allocation_failure :: proc(t: ^testing.T) {
	for fail_from in 0 ..< 2 {
		g: Leak_Guard
		a := leak_begin(&g, fail_from)
		l: Tool_Ledger
		tool_ledger_init(&l, a)
		change, st := tool_ledger_start(&l, "abc", .Read)
		testing.expect_value(t, st, Tool_Status.Memory)
		testing.expect_value(t, change, Tool_Change.None)
		testing.expect_value(t, l.counts, Tool_Counts{})
		tool_ledger_destroy(&l)
		leak_end(t, &g, "ledger")
	}
}

@(test)
test_tool_ledger_error_marks_only_started_failures :: proc(t: ^testing.T) {
	e := Agent_Error{kind = .Transport, retryable = true}
	l: Tool_Ledger
	tool_ledger_init(&l, context.allocator)
	defer tool_ledger_destroy(&l)
	testing.expect_value(t, tool_ledger_error(&l, e), e)
	tool_ledger_start(&l, "a", .Read)
	out := tool_ledger_error(&l, e)
	testing.expect_value(t, out.unknown_outcome, true)
	testing.expect_value(t, out.retryable, false)
	testing.expect_value(t, tool_ledger_error(&l, Agent_Error{}), Agent_Error{})
}
