const std = @import("std");
const prog_mod = @import("prog.zig");
const utf8 = @import("../unicode/utf8.zig");
const Prog = prog_mod.Prog;
const Inst = prog_mod.Inst;
const Range = prog_mod.Range;
const Rune = prog_mod.Rune;
const UnicodeClass = prog_mod.UnicodeClass;
const Allocator = std.mem.Allocator;

pub const Error = error{
    BadPattern,
    UnmatchedParen,
    UnmatchedBracket,
    TrailingBackslash,
};

pub const Flags = struct {
    case_insensitive: bool = false,
    multiline: bool = false,
    dot_nl: bool = false,
    ungreedy: bool = false,
};

const Frag = struct {
    start: u32,
    out: std.ArrayList(u32),
};

pub const Compiler = struct {
    allocator: Allocator,
    pattern: []const u8,
    pos: usize = 0,
    prog: Prog,
    flags: Flags = .{},
    next_cap: u32 = 1,
    subexp_names: std.ArrayList(?[]const u8),

    pub fn compile(allocator: Allocator, pattern: []const u8) (Error || Allocator.Error)!Prog {
        var c = Compiler{
            .allocator = allocator,
            .pattern = pattern,
            .pos = 0,
            .prog = Prog.init(allocator),
            .subexp_names = std.ArrayList(?[]const u8).empty,
        };
        errdefer {
            for (c.subexp_names.items) |maybe_name| {
                if (maybe_name) |name| allocator.free(name);
            }
            c.subexp_names.deinit(allocator);
            c.prog.deinit();
        }

        // Index 0 represents the whole match; subexp_names[0] is null.
        try c.subexp_names.append(allocator, null);
        c.prog.pattern = if (pattern.len > 0) try allocator.dupe(u8, pattern) else &.{};

        var body = try c.parseAlt();
        defer body.out.deinit(c.allocator);
        if (c.pos < c.pattern.len) {
            return Error.BadPattern;
        }

        const save_start = try c.emit(.{ .op = .save, .cap_idx = 0 });
        const save_end = try c.emit(.{ .op = .save, .cap_idx = 1 });
        const match_inst = try c.emit(.{ .op = .match });

        c.prog.insts.items[save_start].out = body.start;
        c.patch(body.out, save_end);
        c.prog.insts.items[save_end].out = match_inst;

        c.prog.start = save_start;
        c.prog.num_caps = c.next_cap * 2;
        c.prog.subexp_names = try c.subexp_names.toOwnedSlice(allocator);
        return c.prog;
    }

    fn emit(self: *Compiler, inst: Inst) Allocator.Error!u32 {
        const id: u32 = @intCast(self.prog.insts.items.len);
        try self.prog.insts.append(self.allocator, inst);
        return id;
    }

    fn patch(self: *Compiler, outs: std.ArrayList(u32), target: u32) void {
        for (outs.items) |idx| {
            var inst = &self.prog.insts.items[idx];
            if (inst.out == prog_mod.unpatched) {
                inst.out = target;
            } else if (inst.out1 == prog_mod.unpatched and inst.op == .split) {
                inst.out1 = target;
            }
        }
    }

    fn makeFrag(self: *Compiler, start: u32) Allocator.Error!Frag {
        var out = std.ArrayList(u32).empty;
        errdefer out.deinit(self.allocator);
        try out.append(self.allocator, start);
        return .{ .start = start, .out = out };
    }

    fn parseAlt(self: *Compiler) (Error || Allocator.Error)!Frag {
        const saved_flags = self.flags;
        defer self.flags = saved_flags;

        var left = try self.parseConcat();
        errdefer left.out.deinit(self.allocator);

        while (self.pos < self.pattern.len and self.pattern[self.pos] == '|') {
            self.pos += 1;
            var right = try self.parseConcat();
            errdefer right.out.deinit(self.allocator);
            const split_idx = try self.emit(.{
                .op = .split,
                .out = left.start,
                .out1 = right.start,
            });

            var merged_out = std.ArrayList(u32).empty;
            errdefer merged_out.deinit(self.allocator);
            for (left.out.items) |o| try merged_out.append(self.allocator, o);
            for (right.out.items) |o| try merged_out.append(self.allocator, o);
            left.out.deinit(self.allocator);
            right.out.deinit(self.allocator);

            left = .{ .start = split_idx, .out = merged_out };
        }

        return left;
    }

    fn parseConcat(self: *Compiler) (Error || Allocator.Error)!Frag {
        var left: ?Frag = null;
        errdefer if (left) |*l| l.out.deinit(self.allocator);

        while (self.pos < self.pattern.len) {
            const ch = self.pattern[self.pos];
            if (ch == '|' or ch == ')') {
                break;
            }
            const piece = try self.parsePiece();
            if (left) |*cur| {
                self.patch(cur.out, piece.start);
                cur.out.deinit(self.allocator);
                cur.out = piece.out;
            } else {
                left = piece;
            }
        }

        if (left) |l| {
            return l;
        }

        const nop = try self.emit(.{ .op = .jump, .out = prog_mod.unpatched });
        return self.makeFrag(nop);
    }

    fn parsePiece(self: *Compiler) (Error || Allocator.Error)!Frag {
        const atom_pos = self.pos;
        const saved_next_cap = self.next_cap;
        const saved_names_len = self.subexp_names.items.len;
        var atom = try self.parseAtom();
        errdefer atom.out.deinit(self.allocator);

        if (self.pos < self.pattern.len) {
            const op_char = self.pattern[self.pos];
            if (op_char == '*' or op_char == '+' or op_char == '?') {
                self.pos += 1;
                var greedy = !self.flags.ungreedy;
                if (self.pos < self.pattern.len and self.pattern[self.pos] == '?') {
                    greedy = !greedy;
                    self.pos += 1;
                }
                try self.rejectChainedQuantifier();
                return self.applyQuantifier(atom, op_char, greedy);
            }
            if (op_char == '{') {
                if (try self.parseRepeatRange()) |rep| {
                    var greedy = !self.flags.ungreedy;
                    if (self.pos < self.pattern.len and self.pattern[self.pos] == '?') {
                        greedy = !greedy;
                        self.pos += 1;
                    }
                    try self.rejectChainedQuantifier();
                    return self.buildRepeat(
                        atom_pos,
                        saved_next_cap,
                        saved_names_len,
                        atom,
                        rep.min,
                        rep.max,
                        greedy,
                    );
                }
            }
        }

        return atom;
    }

    fn rejectChainedQuantifier(self: *Compiler) Error!void {
        if (self.pos < self.pattern.len) {
            const next_ch = self.pattern[self.pos];
            if (next_ch == '*' or next_ch == '+' or next_ch == '?') {
                return Error.BadPattern;
            }
            if (next_ch == '{') {
                const saved = self.pos;
                if (try self.parseRepeatRange() != null) {
                    self.pos = saved;
                    return Error.BadPattern;
                }
                self.pos = saved;
            }
        }
    }

    fn applyQuantifier(
        self: *Compiler,
        atom_in: Frag,
        op_char: u8,
        greedy: bool,
    ) Allocator.Error!Frag {
        var atom = atom_in;
        if (op_char == '*') {
            const split_idx = try self.emit(.{
                .op = .split,
                .out = if (greedy) atom.start else prog_mod.unpatched,
                .out1 = if (greedy) prog_mod.unpatched else atom.start,
            });
            var out = std.ArrayList(u32).empty;
            errdefer out.deinit(self.allocator);
            try out.append(self.allocator, split_idx);
            self.patch(atom.out, split_idx);
            atom.out.deinit(self.allocator);
            return .{ .start = split_idx, .out = out };
        } else if (op_char == '+') {
            const split_idx = try self.emit(.{
                .op = .split,
                .out = if (greedy) atom.start else prog_mod.unpatched,
                .out1 = if (greedy) prog_mod.unpatched else atom.start,
            });
            var out = std.ArrayList(u32).empty;
            errdefer out.deinit(self.allocator);
            try out.append(self.allocator, split_idx);
            self.patch(atom.out, split_idx);
            atom.out.deinit(self.allocator);
            return .{ .start = atom.start, .out = out };
        } else {
            const split_idx = try self.emit(.{
                .op = .split,
                .out = if (greedy) atom.start else prog_mod.unpatched,
                .out1 = if (greedy) prog_mod.unpatched else atom.start,
            });
            var out = std.ArrayList(u32).empty;
            errdefer out.deinit(self.allocator);
            for (atom.out.items) |o| try out.append(self.allocator, o);
            try out.append(self.allocator, split_idx);
            atom.out.deinit(self.allocator);
            return .{ .start = split_idx, .out = out };
        }
    }

    const RepeatRange = struct {
        min: u32,
        max: ?u32,
    };

    const max_repeat_count: u32 = 1000;

    fn parseRepeatRange(self: *Compiler) Error!?RepeatRange {
        const saved = self.pos;
        self.pos += 1; // skip '{'

        const min_val = self.parseUint() orelse {
            self.pos = saved;
            return null;
        };
        var max_val: ?u32 = min_val;
        if (self.pos < self.pattern.len and self.pattern[self.pos] == ',') {
            self.pos += 1;
            if (self.pos < self.pattern.len and self.pattern[self.pos] == '}') {
                max_val = null;
            } else {
                max_val = self.parseUint() orelse {
                    self.pos = saved;
                    return null;
                };
            }
        }
        if (self.pos >= self.pattern.len or self.pattern[self.pos] != '}') {
            self.pos = saved;
            return null;
        }
        self.pos += 1; // skip '}'

        if (min_val > max_repeat_count) return Error.BadPattern;
        if (max_val) |m| {
            if (m > max_repeat_count or m < min_val) return Error.BadPattern;
        }
        return .{ .min = min_val, .max = max_val };
    }

    fn parseUint(self: *Compiler) ?u32 {
        const start = self.pos;
        var val: u32 = 0;
        while (self.pos < self.pattern.len) {
            const ch = self.pattern[self.pos];
            if (ch < '0' or ch > '9') break;
            val = std.math.mul(u32, val, 10) catch return null;
            val = std.math.add(u32, val, ch - '0') catch return null;
            self.pos += 1;
        }
        if (self.pos == start) return null;
        return val;
    }

    fn buildRepeat(
        self: *Compiler,
        atom_pos: usize,
        saved_next_cap: u32,
        saved_names_len: usize,
        first_atom: Frag,
        min_rep: u32,
        max_rep: ?u32,
        greedy: bool,
    ) (Error || Allocator.Error)!Frag {
        const after_pos = self.pos;
        var atom = first_atom;
        errdefer atom.out.deinit(self.allocator);

        if (min_rep == 0 and max_rep != null and max_rep.? == 0) {
            atom.out.deinit(self.allocator);
            self.rollbackCaps(saved_next_cap, saved_names_len);
            const nop = try self.emit(.{ .op = .jump, .out = prog_mod.unpatched });
            return self.makeFrag(nop);
        }

        // Note: re-parsing an atom that contains captures would allocate duplicate capture slots.
        // Rollback capture allocation for extra copies so capture indices stay consistent with the first copy.
        var result: ?Frag = null;
        errdefer if (result) |*r| r.out.deinit(self.allocator);

        if (min_rep > 0) {
            result = atom;
            atom.out = std.ArrayList(u32).empty;
            var i: u32 = 1;
            while (i < min_rep) : (i += 1) {
                self.pos = atom_pos;
                const copy = try self.parseRepeatedAtom(saved_next_cap);
                self.patch(result.?.out, copy.start);
                result.?.out.deinit(self.allocator);
                result.?.out = copy.out;
            }
        } else {
            if (max_rep == null) {
                self.pos = after_pos;
                const star = try self.applyQuantifier(atom, '*', greedy);
                atom.out = std.ArrayList(u32).empty;
                return star;
            }
            const opt = try self.applyQuantifier(atom, '?', greedy);
            atom.out = std.ArrayList(u32).empty;
            result = opt;
        }

        if (max_rep == null) {
            self.pos = atom_pos;
            const tail_atom = try self.parseRepeatedAtom(saved_next_cap);
            const star = try self.applyQuantifier(tail_atom, '*', greedy);
            self.patch(result.?.out, star.start);
            result.?.out.deinit(self.allocator);
            result.?.out = star.out;
        } else {
            const start_opt: u32 = if (min_rep == 0) 1 else min_rep;
            var i: u32 = start_opt;
            while (i < max_rep.?) : (i += 1) {
                self.pos = atom_pos;
                const opt_atom = try self.parseRepeatedAtom(saved_next_cap);
                const opt = try self.applyQuantifier(opt_atom, '?', greedy);
                self.patch(result.?.out, opt.start);
                result.?.out.deinit(self.allocator);
                result.?.out = opt.out;
            }
        }

        self.pos = after_pos;
        const final = result.?;
        result = null;
        return final;
    }

    /// Re-parses a repeated atom and remaps any `.save` instructions back to `base_cap`
    /// so repeated captures share the same slots (last iteration wins, matching Go/RE2).
    fn parseRepeatedAtom(self: *Compiler, base_cap: u32) (Error || Allocator.Error)!Frag {
        const rep_cap_base = self.next_cap;
        const rep_names_len = self.subexp_names.items.len;
        const inst_start = self.prog.insts.items.len;

        const frag = try self.parseAtom();
        const cap_delta = (rep_cap_base - base_cap) * 2;
        if (cap_delta > 0) {
            for (self.prog.insts.items[inst_start..]) |*inst| {
                if (inst.op == .save and inst.cap_idx >= rep_cap_base * 2) {
                    inst.cap_idx -= cap_delta;
                }
            }
        }
        self.rollbackCaps(rep_cap_base, rep_names_len);
        return frag;
    }

    fn rollbackCaps(self: *Compiler, target_cap: u32, target_names_len: usize) void {
        while (self.subexp_names.items.len > target_names_len) {
            if (self.subexp_names.pop()) |maybe_name| {
                if (maybe_name) |name| self.allocator.free(name);
            }
        }
        self.next_cap = target_cap;
    }

    fn parseAtom(self: *Compiler) (Error || Allocator.Error)!Frag {
        if (self.pos >= self.pattern.len) return Error.BadPattern;
        const ch = self.pattern[self.pos];

        if (ch == '*' or ch == '+' or ch == '?') {
            return Error.BadPattern;
        }

        if (ch == '{') {
            const saved = self.pos;
            if (try self.parseRepeatRange() != null) {
                return Error.BadPattern;
            }
            self.pos = saved;
        }

        if (ch == '(') {
            return self.parseGroup();
        }

        if (ch == '.') {
            self.pos += 1;
            const idx = try self.emit(.{ .op = .any, .dot_nl = self.flags.dot_nl });
            return self.makeFrag(idx);
        }

        if (ch == '^') {
            self.pos += 1;
            const idx = try self.emit(.{ .op = .assert_start, .multiline = self.flags.multiline });
            return self.makeFrag(idx);
        }

        if (ch == '$') {
            self.pos += 1;
            const idx = try self.emit(.{ .op = .assert_end, .multiline = self.flags.multiline });
            return self.makeFrag(idx);
        }

        if (ch == '[') {
            return self.parseClass();
        }

        if (ch == '\\') {
            return self.parseEscapeAtom();
        }

        const d = utf8.decodeRune(self.pattern[self.pos..]);
        self.pos += d.size;
        const idx = try self.emit(.{
            .op = .char,
            .rune = d.rune,
            .fold = self.flags.case_insensitive,
        });
        return self.makeFrag(idx);
    }

    fn parseGroup(self: *Compiler) (Error || Allocator.Error)!Frag {
        self.pos += 1; // skip '('
        if (self.pos < self.pattern.len and self.pattern[self.pos] == '?') {
            self.pos += 1; // skip '?'
            if (self.pos >= self.pattern.len) return Error.UnmatchedParen;

            // Non-capturing group `(?:...)`
            if (self.pattern[self.pos] == ':') {
                self.pos += 1;
                var frag = try self.parseAlt();
                errdefer frag.out.deinit(self.allocator);
                if (self.pos >= self.pattern.len or self.pattern[self.pos] != ')') {
                    return Error.UnmatchedParen;
                }
                self.pos += 1;
                return frag;
            }

            // Named capture group `(?P<name>...)`
            if (self.pos + 1 < self.pattern.len and
                self.pattern[self.pos] == 'P' and
                self.pattern[self.pos + 1] == '<')
            {
                self.pos += 2; // skip "P<"
                const name_start = self.pos;
                while (self.pos < self.pattern.len and self.pattern[self.pos] != '>') {
                    self.pos += 1;
                }
                if (self.pos >= self.pattern.len or self.pos == name_start) {
                    return Error.BadPattern;
                }
                const name = self.pattern[name_start..self.pos];
                self.pos += 1; // skip '>'
                return self.parseCaptureBody(name);
            }

            // Flag group `(?flags)` or `(?flags:...)`
            var new_flags = self.flags;
            var setting = true;
            var saw_flag = false;
            while (self.pos < self.pattern.len) {
                const fc = self.pattern[self.pos];
                if (fc == ':' or fc == ')') break;
                self.pos += 1;
                switch (fc) {
                    '-' => {
                        if (!setting) return Error.BadPattern;
                        setting = false;
                    },
                    'i' => {
                        new_flags.case_insensitive = setting;
                        saw_flag = true;
                    },
                    'm' => {
                        new_flags.multiline = setting;
                        saw_flag = true;
                    },
                    's' => {
                        new_flags.dot_nl = setting;
                        saw_flag = true;
                    },
                    'U' => {
                        new_flags.ungreedy = setting;
                        saw_flag = true;
                    },
                    else => return Error.BadPattern,
                }
            }
            if (!saw_flag or self.pos >= self.pattern.len) return Error.BadPattern;

            if (self.pattern[self.pos] == ')') {
                // Standalone flag declaration `(?i)` applies to the remainder of current alternation branch.
                self.pos += 1;
                self.flags = new_flags;
                const nop = try self.emit(.{ .op = .jump, .out = prog_mod.unpatched });
                return self.makeFrag(nop);
            }

            // Scoped flag group `(?i:...)`
            self.pos += 1; // skip ':'
            const prev_flags = self.flags;
            self.flags = new_flags;
            defer self.flags = prev_flags;

            var frag = try self.parseAlt();
            errdefer frag.out.deinit(self.allocator);
            if (self.pos >= self.pattern.len or self.pattern[self.pos] != ')') {
                return Error.UnmatchedParen;
            }
            self.pos += 1;
            return frag;
        }

        return self.parseCaptureBody(null);
    }

    fn parseCaptureBody(self: *Compiler, name: ?[]const u8) (Error || Allocator.Error)!Frag {
        const cap_id = self.next_cap;
        self.next_cap += 1;
        {
            const owned_name: ?[]const u8 = if (name) |n| try self.allocator.dupe(u8, n) else null;
            errdefer if (owned_name) |n| self.allocator.free(n);
            try self.subexp_names.append(self.allocator, owned_name);
        }

        var inner = try self.parseAlt();
        errdefer inner.out.deinit(self.allocator);
        if (self.pos >= self.pattern.len or self.pattern[self.pos] != ')') {
            return Error.UnmatchedParen;
        }
        self.pos += 1;

        const save_open = try self.emit(.{ .op = .save, .cap_idx = cap_id * 2 });
        const save_close = try self.emit(.{ .op = .save, .cap_idx = cap_id * 2 + 1 });
        self.prog.insts.items[save_open].out = inner.start;
        self.patch(inner.out, save_close);
        inner.out.deinit(self.allocator);

        var out = std.ArrayList(u32).empty;
        errdefer out.deinit(self.allocator);
        try out.append(self.allocator, save_close);
        return .{ .start = save_open, .out = out };
    }

    fn parseEscapeAtom(self: *Compiler) (Error || Allocator.Error)!Frag {
        self.pos += 1; // skip '\'
        if (self.pos >= self.pattern.len) return Error.TrailingBackslash;
        const esc = self.pattern[self.pos];
        self.pos += 1;

        switch (esc) {
            'b' => return self.makeFrag(try self.emit(.{ .op = .assert_word_boundary, .negated = false })),
            'B' => return self.makeFrag(try self.emit(.{ .op = .assert_word_boundary, .negated = true })),
            'A' => return self.makeFrag(try self.emit(.{ .op = .assert_text_start })),
            'z' => return self.makeFrag(try self.emit(.{ .op = .assert_text_end })),
            'd' => return self.makeClassRanges(&digit_ranges, false),
            'D' => return self.makeClassRanges(&digit_ranges, true),
            'w' => return self.makeClassRanges(&word_ranges, false),
            'W' => return self.makeClassRanges(&word_ranges, true),
            's' => return self.makeClassRanges(&space_ranges, false),
            'S' => return self.makeClassRanges(&space_ranges, true),
            'p', 'P' => {
                const uc = try self.parseUnicodeProperty();
                return self.makeFrag(try self.emit(.{
                    .op = .unicode_class,
                    .unicode_class = uc,
                    .negated = (esc == 'P'),
                }));
            },
            'x' => {
                const r = try self.parseHexEscape();
                return self.makeFrag(try self.emit(.{
                    .op = .char,
                    .rune = r,
                    .fold = self.flags.case_insensitive,
                }));
            },
            else => {
                return self.makeFrag(try self.emit(.{
                    .op = .char,
                    .rune = decodeEscapeChar(esc),
                    .fold = self.flags.case_insensitive,
                }));
            },
        }
    }

    /// Parses a supported subset of `\p{...}` / `\P{...}` Unicode property classes.
    fn parseUnicodeProperty(self: *Compiler) Error!UnicodeClass {
        if (self.pos >= self.pattern.len) return Error.BadPattern;
        var name: []const u8 = undefined;
        if (self.pattern[self.pos] == '{') {
            self.pos += 1;
            const start = self.pos;
            while (self.pos < self.pattern.len and self.pattern[self.pos] != '}') {
                self.pos += 1;
            }
            if (self.pos >= self.pattern.len or self.pos == start) return Error.BadPattern;
            name = self.pattern[start..self.pos];
            self.pos += 1;
        } else {
            name = self.pattern[self.pos .. self.pos + 1];
            self.pos += 1;
        }

        if (std.mem.eql(u8, name, "L") or std.mem.eql(u8, name, "Letter")) return .letter;
        if (std.mem.eql(u8, name, "Lu") or std.mem.eql(u8, name, "Uppercase_Letter")) return .upper;
        if (std.mem.eql(u8, name, "Ll") or std.mem.eql(u8, name, "Lowercase_Letter")) return .lower;
        if (std.mem.eql(u8, name, "N") or std.mem.eql(u8, name, "Number")) return .number;
        if (std.mem.eql(u8, name, "Nd") or std.mem.eql(u8, name, "Decimal_Number")) return .digit;
        if (std.mem.eql(u8, name, "Z") or std.mem.eql(u8, name, "Separator")) return .space;
        if (std.mem.eql(u8, name, "P") or std.mem.eql(u8, name, "Punctuation")) return .punct;
        if (std.mem.eql(u8, name, "S") or std.mem.eql(u8, name, "Symbol")) return .symbol;
        if (std.mem.eql(u8, name, "Han")) return .han;
        return Error.BadPattern;
    }

    fn parseHexEscape(self: *Compiler) Error!Rune {
        if (self.pos >= self.pattern.len) return Error.BadPattern;
        if (self.pattern[self.pos] == '{') {
            self.pos += 1;
            const start = self.pos;
            while (self.pos < self.pattern.len and self.pattern[self.pos] != '}') {
                self.pos += 1;
            }
            if (self.pos >= self.pattern.len or self.pos == start or self.pos - start > 6) {
                return Error.BadPattern;
            }
            const hex_str = self.pattern[start..self.pos];
            self.pos += 1;
            const val = std.fmt.parseInt(u32, hex_str, 16) catch return Error.BadPattern;
            if (val > utf8.MaxRune or (val >= 0xD800 and val <= 0xDFFF)) {
                return Error.BadPattern;
            }
            return @intCast(val);
        }

        if (self.pos + 2 > self.pattern.len) return Error.BadPattern;
        const val = std.fmt.parseInt(u8, self.pattern[self.pos .. self.pos + 2], 16) catch {
            return Error.BadPattern;
        };
        self.pos += 2;
        return val;
    }

    const digit_ranges = [_]Range{.{ .lo = '0', .hi = '9' }};
    const word_ranges = [_]Range{
        .{ .lo = 'a', .hi = 'z' },
        .{ .lo = 'A', .hi = 'Z' },
        .{ .lo = '0', .hi = '9' },
        .{ .lo = '_', .hi = '_' },
    };
    const space_ranges = [_]Range{
        .{ .lo = '\t', .hi = '\r' }, // \t, \n, \v, \f, \r
        .{ .lo = ' ', .hi = ' ' },
    };
    const alpha_ranges = [_]Range{
        .{ .lo = 'A', .hi = 'Z' },
        .{ .lo = 'a', .hi = 'z' },
    };
    const alnum_ranges = [_]Range{
        .{ .lo = '0', .hi = '9' },
        .{ .lo = 'A', .hi = 'Z' },
        .{ .lo = 'a', .hi = 'z' },
    };
    const xdigit_ranges = [_]Range{
        .{ .lo = '0', .hi = '9' },
        .{ .lo = 'A', .hi = 'F' },
        .{ .lo = 'a', .hi = 'f' },
    };
    const blank_ranges = [_]Range{
        .{ .lo = '\t', .hi = '\t' },
        .{ .lo = ' ', .hi = ' ' },
    };
    const ascii_ranges = [_]Range{.{ .lo = 0, .hi = 0x7F }};
    const punct_ranges = [_]Range{
        .{ .lo = '!', .hi = '/' },
        .{ .lo = ':', .hi = '@' },
        .{ .lo = '[', .hi = '`' },
        .{ .lo = '{', .hi = '~' },
    };

    fn escapeClassRanges(esc: u8) ?struct { ranges: []const Range, negated: bool } {
        return switch (esc) {
            'd' => .{ .ranges = &digit_ranges, .negated = false },
            'D' => .{ .ranges = &digit_ranges, .negated = true },
            'w' => .{ .ranges = &word_ranges, .negated = false },
            'W' => .{ .ranges = &word_ranges, .negated = true },
            's' => .{ .ranges = &space_ranges, .negated = false },
            'S' => .{ .ranges = &space_ranges, .negated = true },
            else => null,
        };
    }

    fn decodeEscapeChar(esc: u8) u8 {
        return switch (esc) {
            'a' => 0x07,
            'f' => 0x0c,
            'n' => '\n',
            'r' => '\r',
            't' => '\t',
            'v' => 0x0b,
            else => esc,
        };
    }

    fn appendInvertedRanges(
        self: *Compiler,
        out: *std.ArrayList(Range),
        sorted_disjoint: []const Range,
    ) Allocator.Error!void {
        var cur: Rune = 0;
        for (sorted_disjoint) |r| {
            if (r.lo > cur) {
                try out.append(self.allocator, .{ .lo = cur, .hi = r.lo - 1 });
            }
            if (r.hi == utf8.MaxRune) return;
            cur = r.hi + 1;
        }
        if (cur <= utf8.MaxRune) {
            try out.append(self.allocator, .{ .lo = cur, .hi = utf8.MaxRune });
        }
    }

    fn parsePosixClass(self: *Compiler, out: *std.ArrayList(Range)) (Error || Allocator.Error)!bool {
        if (self.pos + 2 > self.pattern.len or self.pattern[self.pos + 1] != ':') {
            return false;
        }
        const saved = self.pos;
        self.pos += 2; // skip "[:"
        const start = self.pos;
        while (self.pos + 1 < self.pattern.len) {
            if (self.pattern[self.pos] == ':' and self.pattern[self.pos + 1] == ']') {
                const name = self.pattern[start..self.pos];
                self.pos += 2; // skip ":]"
                const slice: []const Range = if (std.mem.eql(u8, name, "digit"))
                    &digit_ranges
                else if (std.mem.eql(u8, name, "alpha"))
                    &alpha_ranges
                else if (std.mem.eql(u8, name, "alnum"))
                    &alnum_ranges
                else if (std.mem.eql(u8, name, "space"))
                    &space_ranges
                else if (std.mem.eql(u8, name, "lower"))
                    &[_]Range{.{ .lo = 'a', .hi = 'z' }}
                else if (std.mem.eql(u8, name, "upper"))
                    &[_]Range{.{ .lo = 'A', .hi = 'Z' }}
                else if (std.mem.eql(u8, name, "xdigit"))
                    &xdigit_ranges
                else if (std.mem.eql(u8, name, "blank"))
                    &blank_ranges
                else if (std.mem.eql(u8, name, "ascii"))
                    &ascii_ranges
                else if (std.mem.eql(u8, name, "word"))
                    &word_ranges
                else if (std.mem.eql(u8, name, "punct"))
                    &punct_ranges
                else
                    return Error.BadPattern;

                for (slice) |r| try out.append(self.allocator, r);
                return true;
            }
            self.pos += 1;
        }
        self.pos = saved;
        return false;
    }

    fn parseClass(self: *Compiler) (Error || Allocator.Error)!Frag {
        self.pos += 1; // skip '['
        var negated = false;
        if (self.pos < self.pattern.len and self.pattern[self.pos] == '^') {
            negated = true;
            self.pos += 1;
        }

        var ranges = std.ArrayList(Range).empty;
        defer ranges.deinit(self.allocator);

        var first = true;
        while (self.pos < self.pattern.len and (first or self.pattern[self.pos] != ']')) {
            first = false;
            if (self.pattern[self.pos] == '[') {
                if (try self.parsePosixClass(&ranges)) continue;
            }

            var lo: Rune = undefined;
            if (self.pattern[self.pos] == '\\') {
                self.pos += 1;
                if (self.pos >= self.pattern.len) return Error.TrailingBackslash;
                const esc = self.pattern[self.pos];
                self.pos += 1;
                if (escapeClassRanges(esc)) |info| {
                    if (self.pos + 1 < self.pattern.len and
                        self.pattern[self.pos] == '-' and
                        self.pattern[self.pos + 1] != ']')
                    {
                        return Error.BadPattern;
                    }
                    if (info.negated) {
                        // `\D`, `\W`, `\S` inside `[...]`: expand complement ranges.
                        // `digit_ranges` and `space_ranges` are sorted; `word_ranges` needs sorted order.
                        if (esc == 'W') {
                            const sorted_word = [_]Range{
                                .{ .lo = '0', .hi = '9' },
                                .{ .lo = 'A', .hi = 'Z' },
                                .{ .lo = '_', .hi = '_' },
                                .{ .lo = 'a', .hi = 'z' },
                            };
                            try self.appendInvertedRanges(&ranges, &sorted_word);
                        } else {
                            try self.appendInvertedRanges(&ranges, info.ranges);
                        }
                    } else {
                        for (info.ranges) |r| try ranges.append(self.allocator, r);
                    }
                    continue;
                } else if (esc == 'x') {
                    lo = try self.parseHexEscape();
                } else {
                    lo = decodeEscapeChar(esc);
                }
            } else {
                const d = utf8.decodeRune(self.pattern[self.pos..]);
                lo = d.rune;
                self.pos += d.size;
            }

            var hi = lo;
            if (self.pos + 1 < self.pattern.len and
                self.pattern[self.pos] == '-' and
                self.pattern[self.pos + 1] != ']')
            {
                self.pos += 1; // skip '-'
                if (self.pattern[self.pos] == '\\') {
                    self.pos += 1;
                    if (self.pos >= self.pattern.len) return Error.TrailingBackslash;
                    const hi_esc = self.pattern[self.pos];
                    self.pos += 1;
                    if (escapeClassRanges(hi_esc) != null) return Error.BadPattern;
                    hi = if (hi_esc == 'x') try self.parseHexEscape() else decodeEscapeChar(hi_esc);
                } else {
                    const d = utf8.decodeRune(self.pattern[self.pos..]);
                    hi = d.rune;
                    self.pos += d.size;
                }
                if (lo > hi) return Error.BadPattern;
            }
            try ranges.append(self.allocator, .{ .lo = lo, .hi = hi });
        }

        if (self.pos >= self.pattern.len or self.pattern[self.pos] != ']') {
            return Error.UnmatchedBracket;
        }
        self.pos += 1; // skip ']'

        return self.makeClassRanges(ranges.items, negated);
    }

    fn makeClassRanges(
        self: *Compiler,
        in_ranges: []const Range,
        negated: bool,
    ) Allocator.Error!Frag {
        const idx = blk: {
            const ranges_copy = try self.allocator.dupe(Range, in_ranges);
            errdefer self.allocator.free(ranges_copy);
            break :blk try self.emit(.{
                .op = .class,
                .ranges = ranges_copy,
                .negated = negated,
                .fold = self.flags.case_insensitive,
            });
        };
        return self.makeFrag(idx);
    }
};
