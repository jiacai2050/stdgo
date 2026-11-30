//! Example demonstrating stdgo.image (RGBA, color, draw, png, gif).
//! Run with: zig build run-image

const std = @import("std");
const stdgo = @import("stdgo");
const image = stdgo.image;

pub fn main(init: std.process.Init) !void {
    const allocator = init.arena.allocator();

    std.debug.print("=== stdgo: image (color, draw, png, gif) Example ===\n\n", .{});

    // 1. RGBA canvas + Porter-Duff compositing
    var canvas = try image.RGBAImage.init(allocator, image.Rectangle.rect(0, 0, 8, 8));
    defer canvas.deinit();

    image.draw.drawColor(&canvas, canvas.bounds(), image.color.RGBA{ .r = 0, .g = 0, .b = 255, .a = 255 }, .src);

    var overlay = try image.RGBAImage.init(allocator, image.Rectangle.rect(0, 0, 4, 4));
    defer overlay.deinit();
    image.draw.drawColor(&overlay, overlay.bounds(), image.color.RGBA{ .r = 255, .g = 255, .b = 0, .a = 128 }, .src);
    image.draw.draw(&canvas, image.Rectangle.rect(0, 0, 4, 4), &overlay, image.Point.pt(0, 0), .over);

    // 2. PNG encode & decode
    var png_storage: [2048]u8 = undefined;
    var png_w = std.Io.Writer.fixed(&png_storage);
    try image.png.encode(allocator, &png_w, &canvas);
    const png_data = png_w.buffered();

    var decoded_png = try image.png.decode(allocator, png_data);
    defer decoded_png.deinit();
    std.debug.print("1. PNG: encoded {d} bytes, decoded {d}x{d}\n", .{
        png_data.len,
        decoded_png.rect.dx(),
        decoded_png.rect.dy(),
    });

    // 3. GIF89a encode & decode
    const gif_bytes = try image.gif.encode(allocator, &canvas);
    defer allocator.free(gif_bytes);

    var decoded_gif = try image.gif.decode(allocator, gif_bytes);
    defer decoded_gif.deinit();
    std.debug.print("2. GIF: encoded {d} bytes ({s}), decoded {d}x{d}\n", .{
        gif_bytes.len,
        gif_bytes[0..6],
        decoded_gif.rect.dx(),
        decoded_gif.rect.dy(),
    });

    std.debug.print("\n=== image demo completed successfully! ===\n", .{});
}
