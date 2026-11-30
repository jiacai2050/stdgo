//! Example demonstrating stdgo.debug (elf, macho, pe, plan9obj, dwarf).
//! Run with: zig build run-debug

const std = @import("std");
const stdgo = @import("stdgo");
const elf = stdgo.debug.elf;
const macho = stdgo.debug.macho;
const pe = stdgo.debug.pe;
const plan9obj = stdgo.debug.plan9obj;
const dwarf = stdgo.debug.dwarf;

pub fn main(init: std.process.Init) !void {
    const allocator = init.arena.allocator();

    std.debug.print("=== stdgo: debug (elf, macho, pe, plan9obj, dwarf) Example ===\n\n", .{});

    // 1. debug.elf
    var elf_buf: [512]u8 = @splat(0);
    @memcpy(elf_buf[0..4], elf.ELFMAG);
    elf_buf[4] = 2; // ELFCLASS64
    elf_buf[5] = 1; // ELFDATA2LSB
    elf_buf[6] = 1; // EV_CURRENT
    elf_buf[7] = 3; // ELFOSABI_LINUX
    std.mem.writeInt(u16, elf_buf[16..18], 2, .little);
    std.mem.writeInt(u16, elf_buf[18..20], 62, .little);
    std.mem.writeInt(u64, elf_buf[24..32], 0x401000, .little);
    std.mem.writeInt(u64, elf_buf[40..48], 64, .little);
    std.mem.writeInt(u16, elf_buf[58..60], 64, .little);
    std.mem.writeInt(u16, elf_buf[60..62], 2, .little);
    std.mem.writeInt(u16, elf_buf[62..64], 1, .little);

    const sh1 = elf_buf[128..192];
    std.mem.writeInt(u32, sh1[0..4], 1, .little);
    std.mem.writeInt(u32, sh1[4..8], 3, .little);
    std.mem.writeInt(u64, sh1[24..32], 192, .little);
    std.mem.writeInt(u64, sh1[32..40], 16, .little);
    @memcpy(elf_buf[192 .. 192 + 11], "\x00.shstrtab\x00");

    var elf_file = try elf.File.parse(allocator, &elf_buf);
    defer elf_file.deinit();
    std.debug.print("1. debug.elf:   {s} {s}, entry=0x{x}\n", .{
        @tagName(elf_file.header.class),
        @tagName(elf_file.header.machine),
        elf_file.header.entry,
    });

    // 2. debug.macho
    var macho_buf: [512]u8 = @splat(0);
    std.mem.writeInt(u32, macho_buf[0..4], macho.Magic64, .little);
    std.mem.writeInt(u32, macho_buf[4..8], @backingInt(macho.Cpu.arm64), .little);
    std.mem.writeInt(u32, macho_buf[12..16], @backingInt(macho.Type.exec), .little);
    std.mem.writeInt(u32, macho_buf[16..20], 1, .little);
    std.mem.writeInt(u32, macho_buf[20..24], 152, .little);

    const seg = macho_buf[32 .. 32 + 152];
    std.mem.writeInt(u32, seg[0..4], @backingInt(macho.LoadCmd.segment_64), .little);
    std.mem.writeInt(u32, seg[4..8], 152, .little);
    @memcpy(seg[8..14], "__TEXT");
    std.mem.writeInt(u32, seg[64..68], 1, .little);
    @memcpy(seg[72..78], "__text");
    @memcpy(seg[88..94], "__TEXT");

    var macho_file = try macho.File.parse(allocator, &macho_buf);
    defer macho_file.deinit();
    std.debug.print("2. debug.macho: {s} {s}, segment={s}\n", .{
        @tagName(macho_file.header.cpu),
        @tagName(macho_file.header.type),
        macho_file.segments[0].header.name,
    });

    // 3. debug.pe
    var pe_buf: [512]u8 = @splat(0);
    std.mem.writeInt(u16, pe_buf[0..2], pe.IMAGE_DOS_SIGNATURE, .little);
    std.mem.writeInt(u32, pe_buf[0x3c..0x40], 128, .little);
    std.mem.writeInt(u32, pe_buf[128..132], pe.IMAGE_NT_SIGNATURE, .little);
    std.mem.writeInt(u16, pe_buf[132..134], @backingInt(pe.Machine.amd64), .little);
    std.mem.writeInt(u16, pe_buf[134..136], 1, .little);
    std.mem.writeInt(u16, pe_buf[148..150], 112, .little);
    std.mem.writeInt(u16, pe_buf[152..154], @backingInt(pe.OptionalHeaderMagic.pe32_plus), .little);
    std.mem.writeInt(u32, pe_buf[168..172], 0x1400, .little);
    std.mem.writeInt(u64, pe_buf[176..184], 0x140000000, .little);
    std.mem.writeInt(u16, pe_buf[220..222], @backingInt(pe.Subsystem.windows_cui), .little);
    @memcpy(pe_buf[264..269], ".text");
    std.mem.writeInt(u32, pe_buf[280..284], 64, .little);
    std.mem.writeInt(u32, pe_buf[284..288], 320, .little);

    var pe_file = try pe.File.parse(allocator, &pe_buf);
    defer pe_file.deinit();
    std.debug.print("3. debug.pe:    {s}, image_base=0x{x}\n", .{
        @tagName(pe_file.file_header.machine),
        pe_file.optional_header.?.image_base,
    });

    // 4. debug.plan9obj
    var p9_buf: [40 + 0x140]u8 = @splat(0);
    std.mem.writeInt(u32, p9_buf[0..4], plan9obj.MagicAMD64, .big);
    std.mem.writeInt(u32, p9_buf[4..8], 0x100, .big);
    std.mem.writeInt(u32, p9_buf[8..12], 0x40, .big);
    std.mem.writeInt(u64, p9_buf[32..40], 0x200020, .big);

    var p9_file = try plan9obj.File.parse(allocator, &p9_buf);
    defer p9_file.deinit();
    std.debug.print("4. debug.plan9: magic=0x{x}, entry=0x{x}\n", .{
        p9_file.header.magic,
        p9_file.header.entry,
    });

    // 5. debug.dwarf
    const d_str = "calc.zig\x00";
    const d_abbrev = [_]u8{
        1,              dwarf.TagCompileUnit, 0,
        dwarf.AttrName, dwarf.FormStrp,       0,
        0,              0,
    };
    var d_info: [16]u8 = undefined;
    std.mem.writeInt(u32, d_info[0..4], 12, .little); // unit length
    std.mem.writeInt(u16, d_info[4..6], 4, .little); // version
    std.mem.writeInt(u32, d_info[6..10], 0, .little); // abbrev offset
    d_info[10] = 4; // addr size
    d_info[11] = 1; // abbrev 1
    std.mem.writeInt(u32, d_info[12..16], 0, .little); // strp offset 0

    var dw_data = try dwarf.Data.init(allocator, .{
        .abbrev = &d_abbrev,
        .info = &d_info,
        .str = d_str,
    });
    defer dw_data.deinit();

    var dw_reader = dw_data.reader();
    defer dw_reader.deinit();
    if (try dw_reader.next(allocator)) |entry_val| {
        var entry = entry_val;
        defer entry.deinit();
        std.debug.print("5. debug.dwarf: unit_count={d}, name='{s}'\n", .{
            dw_data.units.len,
            entry.attrString(dwarf.AttrName) orelse "(none)",
        });
    }

    std.debug.print("\n=== debug demo completed successfully! ===\n", .{});
}
