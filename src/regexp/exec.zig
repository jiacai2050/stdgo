const std = @import("std");
const prog_mod = @import("prog.zig");
const utf8 = @import("../unicode/utf8.zig");
const unicode_letter = @import("../unicode/letter.zig");
const Prog = prog_mod.Prog;
const Rune = prog_mod.Rune;
const Range = prog_mod.Range;
const UnicodeClass = prog_mod.UnicodeClass;
const Allocator = std.mem.Allocator;

pub const MatchResult = struct {
    start: usize,
    end: usize,
};

pub const VM = struct {
    prog: *const Prog,
    allocator: Allocator,

    pub const max_inline_insts = 64;

    const Thread = struct {
        pc: u32,
        start_pos: usize,
        cap_slot: usize,
    };

    const StackFrame = struct {
        pc: u32,
        cap_slot: usize,
    };

    const ThreadList = struct {
        slice: []Thread,
        len: usize = 0,
        allocator: ?Allocator = null,

        fn initSlice(buf: []Thread) ThreadList {
            return .{
                .slice = buf,
                .len = 0,
                .allocator = null,
            };
        }

        fn initAlloc(allocator: Allocator, capacity: usize) Allocator.Error!ThreadList {
            const buf = try allocator.alloc(Thread, capacity);
            return .{
                .slice = buf,
                .len = 0,
                .allocator = allocator,
            };
        }

        fn deinit(self: *ThreadList) void {
            if (self.allocator) |alloc| {
                alloc.free(self.slice);
                self.slice = &.{};
            }
        }

        fn clearRetainingCapacity(self: *ThreadList) void {
            self.len = 0;
        }

        fn items(self: *const ThreadList) []const Thread {
            return self.slice[0..self.len];
        }

        fn append(self: *ThreadList, allocator: Allocator, thread: Thread) Allocator.Error!void {
            if (self.len < self.slice.len) {
                self.slice[self.len] = thread;
                self.len += 1;
                return;
            }
            if (self.allocator) |alloc| {
                const new_cap = @max(self.slice.len * 2, 8);
                self.slice = try alloc.realloc(self.slice, new_cap);
                self.slice[self.len] = thread;
                self.len += 1;
                return;
            }
            const new_cap = @max(self.slice.len * 2, 8);
            const new_slice = try allocator.alloc(Thread, new_cap);
            @memcpy(new_slice[0..self.len], self.slice[0..self.len]);
            self.slice = new_slice;
            self.allocator = allocator;
            self.slice[self.len] = thread;
            self.len += 1;
        }
    };

    pub fn init(allocator: Allocator, prog: *const Prog) VM {
        return .{
            .prog = prog,
            .allocator = allocator,
        };
    }

    pub fn match(self: *const VM, text: []const u8) Allocator.Error!bool {
        const res = try self.find(text);
        return res != null;
    }

    pub fn find(self: *const VM, text: []const u8) Allocator.Error!?MatchResult {
        return self.findAt(text, 0, false, null);
    }

    /// Searches for a match in `text` starting at byte offset `start_offset`.
    /// When `out_caps` is provided, its length must equal `prog.num_caps`.
    pub fn findAt(
        self: *const VM,
        text: []const u8,
        start_offset: usize,
        longest: bool,
        out_caps: ?[]?usize,
    ) Allocator.Error!?MatchResult {
        const num_insts = self.prog.insts.items.len;
        if (num_insts == 0 or start_offset > text.len) return null;
        if (out_caps) |caps| {
            std.debug.assert(caps.len == self.prog.num_caps);
        }

        const num_caps: usize = if (out_caps != null) self.prog.num_caps else 0;

        var visited_buf: [max_inline_insts]bool = undefined;
        const visited = if (num_insts <= max_inline_insts)
            visited_buf[0..num_insts]
        else
            try self.allocator.alloc(bool, num_insts);
        defer if (num_insts > max_inline_insts) self.allocator.free(visited);

        var stack_buf: [max_inline_insts]StackFrame = undefined;
        const stack = if (num_insts <= max_inline_insts)
            stack_buf[0..num_insts]
        else
            try self.allocator.alloc(StackFrame, num_insts);
        defer if (num_insts > max_inline_insts) self.allocator.free(stack);

        var cur_buf: [max_inline_insts]Thread = undefined;
        var next_buf: [max_inline_insts]Thread = undefined;

        var cur_threads = if (num_insts <= max_inline_insts)
            ThreadList.initSlice(&cur_buf)
        else
            try ThreadList.initAlloc(self.allocator, num_insts);
        defer cur_threads.deinit();

        var next_threads = if (num_insts <= max_inline_insts)
            ThreadList.initSlice(&next_buf)
        else
            try ThreadList.initAlloc(self.allocator, num_insts);
        defer next_threads.deinit();

        const cap_pool_len = if (num_caps > 0) num_insts * num_caps else 0;
        // `work_caps` needs room for initial slot (1) + up to `num_insts` `.save` copy-on-write snapshots.
        const work_pool_len = if (num_caps > 0) (num_insts + 1) * num_caps else 0;
        var cur_caps: []?usize = if (cap_pool_len > 0) try self.allocator.alloc(?usize, cap_pool_len) else &.{};
        defer if (cap_pool_len > 0) self.allocator.free(cur_caps);
        var next_caps: []?usize = if (cap_pool_len > 0) try self.allocator.alloc(?usize, cap_pool_len) else &.{};
        defer if (cap_pool_len > 0) self.allocator.free(next_caps);
        const work_caps: []?usize = if (work_pool_len > 0) try self.allocator.alloc(?usize, work_pool_len) else &.{};
        defer if (work_pool_len > 0) self.allocator.free(work_caps);

        var best_match: ?MatchResult = null;
        @memset(visited, false);

        var pos: usize = start_offset;
        while (true) {
            if (best_match == null) {
                if (num_caps > 0) {
                    @memset(work_caps[0..num_caps], null);
                }
                try self.addThread(
                    &cur_threads,
                    cur_caps,
                    work_caps,
                    num_caps,
                    self.prog.start,
                    pos,
                    text,
                    visited,
                    stack,
                    pos,
                );
            }

            const active = cur_threads.items();
            if (active.len == 0) {
                if (best_match != null or pos >= text.len) break;
                @memset(visited, false);
                const d = utf8.decodeRune(text[pos..]);
                pos += d.size;
                continue;
            }

            var limit: usize = active.len;
            for (active, 0..) |t, idx| {
                if (self.prog.insts.items[t.pc].op == .match) {
                    const should_take = if (best_match) |bm|
                        (t.start_pos < bm.start) or
                            (t.start_pos == bm.start and (!longest or pos > bm.end))
                    else
                        true;

                    if (should_take) {
                        best_match = .{ .start = t.start_pos, .end = pos };
                        if (out_caps) |dst| {
                            const src_off = t.cap_slot * num_caps;
                            @memcpy(dst, cur_caps[src_off .. src_off + num_caps]);
                        }
                    }

                    if (!longest) {
                        limit = idx;
                        break;
                    }
                }
            }

            if (pos >= text.len or (!longest and limit == 0)) break;

            const d = utf8.decodeRune(text[pos..]);
            const ch = d.rune;
            const next_pos = pos + d.size;

            @memset(visited, false);
            next_threads.clearRetainingCapacity();

            for (active[0..limit]) |t| {
                const inst = self.prog.insts.items[t.pc];
                var matched = false;
                switch (inst.op) {
                    .char => {
                        matched = matchRune(inst.rune, ch, inst.fold);
                    },
                    .any => {
                        matched = inst.dot_nl or (ch != '\n');
                    },
                    .class => {
                        matched = matchClass(inst.ranges, ch, inst.fold) != inst.negated;
                    },
                    .unicode_class => {
                        matched = matchUnicodeClass(inst.unicode_class, ch) != inst.negated;
                    },
                    else => {},
                }

                if (matched) {
                    if (num_caps > 0) {
                        const src_off = t.cap_slot * num_caps;
                        @memcpy(work_caps[0..num_caps], cur_caps[src_off .. src_off + num_caps]);
                    }
                    try self.addThread(
                        &next_threads,
                        next_caps,
                        work_caps,
                        num_caps,
                        inst.out,
                        next_pos,
                        text,
                        visited,
                        stack,
                        t.start_pos,
                    );
                }
            }

            const tmp_t = cur_threads;
            cur_threads = next_threads;
            next_threads = tmp_t;

            const tmp_c = cur_caps;
            cur_caps = next_caps;
            next_caps = tmp_c;

            pos = next_pos;
        }

        return best_match;
    }

    fn addThread(
        self: *const VM,
        list: *ThreadList,
        dst_caps: []?usize,
        work_caps: []?usize,
        num_caps: usize,
        start_pc: u32,
        pos: usize,
        text: []const u8,
        visited: []bool,
        stack: []StackFrame,
        start_pos: usize,
    ) Allocator.Error!void {
        var next_work_slot: usize = 1;
        var sp: usize = 0;
        stack[sp] = .{ .pc = start_pc, .cap_slot = 0 };
        sp += 1;

        while (sp > 0) {
            sp -= 1;
            const frame = stack[sp];
            const pc = frame.pc;
            if (pc >= self.prog.insts.items.len) continue;
            if (visited[pc]) continue;
            visited[pc] = true;

            const inst = self.prog.insts.items[pc];
            switch (inst.op) {
                .split => {
                    stack[sp] = .{ .pc = inst.out1, .cap_slot = frame.cap_slot };
                    sp += 1;
                    stack[sp] = .{ .pc = inst.out, .cap_slot = frame.cap_slot };
                    sp += 1;
                },
                .jump => {
                    stack[sp] = .{ .pc = inst.out, .cap_slot = frame.cap_slot };
                    sp += 1;
                },
                .save => {
                    var next_slot = frame.cap_slot;
                    if (num_caps > 0 and inst.cap_idx < num_caps) {
                        next_slot = next_work_slot;
                        next_work_slot += 1;
                        const src_off = frame.cap_slot * num_caps;
                        const dst_off = next_slot * num_caps;
                        @memcpy(work_caps[dst_off .. dst_off + num_caps], work_caps[src_off .. src_off + num_caps]);
                        work_caps[dst_off + inst.cap_idx] = pos;
                    }
                    stack[sp] = .{ .pc = inst.out, .cap_slot = next_slot };
                    sp += 1;
                },
                .assert_start => {
                    const ok = (pos == 0) or (inst.multiline and pos > 0 and text[pos - 1] == '\n');
                    if (ok) {
                        stack[sp] = .{ .pc = inst.out, .cap_slot = frame.cap_slot };
                        sp += 1;
                    }
                },
                .assert_end => {
                    const ok = (pos == text.len) or (inst.multiline and pos < text.len and text[pos] == '\n');
                    if (ok) {
                        stack[sp] = .{ .pc = inst.out, .cap_slot = frame.cap_slot };
                        sp += 1;
                    }
                },
                .assert_text_start => {
                    if (pos == 0) {
                        stack[sp] = .{ .pc = inst.out, .cap_slot = frame.cap_slot };
                        sp += 1;
                    }
                },
                .assert_text_end => {
                    if (pos == text.len) {
                        stack[sp] = .{ .pc = inst.out, .cap_slot = frame.cap_slot };
                        sp += 1;
                    }
                },
                .assert_word_boundary => {
                    if (isWordBoundary(text, pos) != inst.negated) {
                        stack[sp] = .{ .pc = inst.out, .cap_slot = frame.cap_slot };
                        sp += 1;
                    }
                },
                else => {
                    const slot = list.len;
                    if (num_caps > 0) {
                        const src_off = frame.cap_slot * num_caps;
                        const dst_off = slot * num_caps;
                        @memcpy(dst_caps[dst_off .. dst_off + num_caps], work_caps[src_off .. src_off + num_caps]);
                    }
                    try list.append(self.allocator, .{
                        .pc = pc,
                        .start_pos = start_pos,
                        .cap_slot = slot,
                    });
                },
            }
        }
    }
};

fn isWordRune(r: Rune) bool {
    return (r >= 'a' and r <= 'z') or
        (r >= 'A' and r <= 'Z') or
        (r >= '0' and r <= '9') or
        r == '_';
}

fn isWordBoundary(text: []const u8, pos: usize) bool {
    const left_word = if (pos > 0) blk: {
        const d = utf8.decodeLastRune(text[0..pos]);
        break :blk isWordRune(d.rune);
    } else false;

    const right_word = if (pos < text.len) blk: {
        const d = utf8.decodeRune(text[pos..]);
        break :blk isWordRune(d.rune);
    } else false;

    return left_word != right_word;
}

fn matchRune(target: Rune, ch: Rune, fold: bool) bool {
    if (target == ch) return true;
    if (!fold) return false;
    if (target < utf8.RuneSelf and ch < utf8.RuneSelf) {
        return std.ascii.toLower(@intCast(target)) == std.ascii.toLower(@intCast(ch));
    }
    var r = unicode_letter.simpleFold(target);
    while (r != target) : (r = unicode_letter.simpleFold(r)) {
        if (r == ch) return true;
    }
    return false;
}

fn inRanges(ranges: []const Range, ch: Rune) bool {
    for (ranges) |r| {
        if (ch >= r.lo and ch <= r.hi) return true;
    }
    return false;
}

fn matchClass(ranges: []const Range, ch: Rune, fold: bool) bool {
    if (inRanges(ranges, ch)) return true;
    if (!fold) return false;
    var r = unicode_letter.simpleFold(ch);
    while (r != ch) : (r = unicode_letter.simpleFold(r)) {
        if (inRanges(ranges, r)) return true;
    }
    return false;
}

fn matchUnicodeClass(uc: UnicodeClass, ch: Rune) bool {
    return switch (uc) {
        .letter => unicode_letter.isLetter(ch),
        .upper => unicode_letter.isUpper(ch),
        .lower => unicode_letter.isLower(ch),
        .number => unicode_letter.isNumber(ch),
        .digit => unicode_letter.isDigit(ch),
        .space => unicode_letter.isSpace(ch),
        .punct => unicode_letter.isPunct(ch),
        // Approximate common ASCII/Unicode symbol blocks rather than full Unicode category tables.
        .symbol => ch == '$' or ch == '+' or (ch >= '<' and ch <= '>') or ch == '^' or ch == '`' or ch == '|' or ch == '~' or
            (ch >= 0x00A2 and ch <= 0x00BF) or (ch >= 0x20A0 and ch <= 0x27BF) or (ch >= 0x1F300 and ch <= 0x1FAFF),
        .han => (ch >= 0x4E00 and ch <= 0x9FFF) or
            (ch >= 0x3400 and ch <= 0x4DBF) or
            (ch >= 0x20000 and ch <= 0x2A6DF),
    };
}

test "VM stack scratch execution" {
    const testing = std.testing;
    var prog = Prog.init(testing.allocator);
    defer prog.deinit();

    try prog.insts.append(testing.allocator, .{ .op = .char, .rune = 'a', .out = 1 });
    try prog.insts.append(testing.allocator, .{ .op = .match });

    const vm = VM.init(testing.allocator, &prog);
    try testing.expect(try vm.match("a"));
    try testing.expect(try vm.match("bac"));
    try testing.expect(!(try vm.match("xyz")));
}

test "VM fallback to heap when insts > max_inline_insts" {
    const testing = std.testing;
    var prog = Prog.init(testing.allocator);
    defer prog.deinit();

    var i: u32 = 0;
    while (i < 68) : (i += 1) {
        try prog.insts.append(testing.allocator, .{ .op = .jump, .out = i + 1 });
    }
    try prog.insts.append(testing.allocator, .{ .op = .char, .rune = 'z', .out = 69 });
    try prog.insts.append(testing.allocator, .{ .op = .match });

    const vm = VM.init(testing.allocator, &prog);
    try testing.expect(try vm.match("z"));
    try testing.expect(!(try vm.match("a")));
}
