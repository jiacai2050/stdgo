const std = @import("std");
const utf8 = @import("../unicode/utf8.zig");
const Allocator = std.mem.Allocator;

pub const Rune = utf8.Rune;

pub const InstOp = enum {
    char,
    any,
    class,
    unicode_class,
    split,
    jump,
    save,
    assert_start,
    assert_end,
    assert_text_start,
    assert_text_end,
    assert_word_boundary,
    match,
};

pub const UnicodeClass = enum {
    letter,
    upper,
    lower,
    number,
    digit,
    space,
    punct,
    symbol,
    han,
};

pub const Range = struct {
    lo: Rune,
    hi: Rune,
};

/// Sentinel instruction index indicating an unpatched transition target.
pub const unpatched: u32 = std.math.maxInt(u32);

pub const Inst = struct {
    op: InstOp,
    rune: Rune = 0,
    out: u32 = unpatched,
    out1: u32 = unpatched,
    cap_idx: u32 = 0,
    ranges: []const Range = &[_]Range{},
    negated: bool = false,
    fold: bool = false,
    multiline: bool = false,
    dot_nl: bool = false,
    unicode_class: UnicodeClass = .letter,
};

pub const Prog = struct {
    allocator: Allocator,
    insts: std.ArrayList(Inst),
    start: u32 = 0,
    num_caps: u32 = 2,
    subexp_names: []const ?[]const u8 = &.{},
    pattern: []const u8 = &.{},

    pub fn init(allocator: Allocator) Prog {
        return .{
            .allocator = allocator,
            .insts = std.ArrayList(Inst).empty,
            .start = 0,
        };
    }

    pub fn deinit(self: *Prog) void {
        for (self.insts.items) |inst| {
            if (inst.ranges.len > 0) {
                self.allocator.free(inst.ranges);
            }
        }
        self.insts.deinit(self.allocator);
        for (self.subexp_names) |maybe_name| {
            if (maybe_name) |name| {
                self.allocator.free(name);
            }
        }
        if (self.subexp_names.len > 0) {
            self.allocator.free(self.subexp_names);
        }
        if (self.pattern.len > 0) {
            self.allocator.free(self.pattern);
        }
    }
};
