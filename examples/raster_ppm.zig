//! Full rendering pipeline: FontSystem -> Buffer -> Raster -> SwashCache.
//!
//! Rasterizes a line of text into an RGBA canvas and renders a compact ASCII
//! preview to stdout (or writes a binary PPM file if an output path is passed).
//!
//! Run with: `zig build run-raster` or `zig build run-raster -- out.ppm`

const std = @import("std");
const cozmic = @import("cozmic");

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    var out_buf: [8192]u8 = undefined;
    var out_file: std.Io.File.Writer = .initStreaming(.stdout(), io, &out_buf);
    const out = &out_file.interface;

    var fs = try cozmic.FontSystem.init(allocator);
    defer fs.deinit();
    _ = fs.loadSystemFonts(io);
    if (!fs.hasShaper()) {
        try out.print("no fonts/shaper available\n", .{});
        try out.flush();
        return;
    }

    var attrs = cozmic.Attrs.init(allocator);
    defer attrs.deinit();
    attrs.family = .sans_serif;
    attrs.color_opt = cozmic.Color.rgb(0xFF, 0xFF, 0xFF);

    var buffer = try cozmic.Buffer.initEmpty(allocator, cozmic.Metrics.new(24.0, 32.0));
    defer buffer.deinit();
    buffer.setSize(320.0, 64.0);
    try buffer.setText("Cozmic!", &attrs, .advanced, null);
    try buffer.shapeUntilScroll(&fs, false);

    // Connect FreeType rasterizer to the FontSystem's registered fonts.
    var raster = try cozmic.Raster.init(allocator);
    defer raster.deinit();
    try raster.addFromFontSystem(&fs, fs.fontIds());

    var cache = cozmic.SwashCache.init(allocator, null);
    defer cache.deinit();
    cache.setRaster(&raster);

    const width: usize = 160;
    const height: usize = 40;
    const canvas = try allocator.alloc(u8, width * height * 3);
    defer allocator.free(canvas);
    @memset(canvas, 0x12); // dark slate background

    const Surface = struct {
        pixels: []u8,
        w: usize,
        h: usize,

        fn blit(ctx: *anyopaque, x: i32, y: i32, rw: u32, rh: u32, color: cozmic.Color) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const alpha = color.a();
            if (alpha == 0) return;
            var dy: u32 = 0;
            while (dy < rh) : (dy += 1) {
                const py = y + @as(i32, @intCast(dy));
                if (py < 0 or py >= @as(i32, @intCast(self.h))) continue;
                var dx: u32 = 0;
                while (dx < rw) : (dx += 1) {
                    const px = x + @as(i32, @intCast(dx));
                    if (px < 0 or px >= @as(i32, @intCast(self.w))) continue;
                    const idx = (@as(usize, @intCast(py)) * self.w + @as(usize, @intCast(px))) * 3;
                    const inv: u16 = 255 - alpha;
                    self.pixels[idx + 0] = @intCast((@as(u16, color.r()) * alpha + @as(u16, self.pixels[idx + 0]) * inv) / 255);
                    self.pixels[idx + 1] = @intCast((@as(u16, color.g()) * alpha + @as(u16, self.pixels[idx + 1]) * inv) / 255);
                    self.pixels[idx + 2] = @intCast((@as(u16, color.b()) * alpha + @as(u16, self.pixels[idx + 2]) * inv) / 255);
                }
            }
        }
    };

    var surface = Surface{ .pixels = canvas, .w = width, .h = height };
    const cb = cozmic.Callback{ .ctx = @ptrCast(&surface), .call = Surface.blit };
    try buffer.draw(&fs, &cache, cozmic.Color.rgb(0xFF, 0xFF, 0xFF), cb);

    if (args.len >= 2) {
        const path = args[1];
        const file = try std.Io.Dir.cwd().createFile(io, path, .{});
        defer file.close(io);
        var fbuf: [4096]u8 = undefined;
        var fw: std.Io.File.Writer = .init(file, io, &fbuf);
        try fw.interface.print("P6\n{d} {d}\n255\n", .{ width, height });
        try fw.interface.writeAll(canvas);
        try fw.interface.flush();
        try out.print("wrote {d}x{d} PPM to {s}\n", .{ width, height, path });
    } else {
        // Print a downsampled ASCII preview of the rasterized text.
        const ramp = " .:-=+*#%@";
        try out.print("rasterized {d}x{d} canvas ({d} cached glyph images, {d} bytes):\n", .{
            width,
            height,
            cache.image_cache.count(),
            cache.image_bytes,
        });
        var y: usize = 0;
        while (y < height) : (y += 2) {
            var x: usize = 0;
            while (x < width) : (x += 2) {
                const idx = (y * width + x) * 3;
                const luma = canvas[idx];
                const ch = ramp[@min(@as(usize, luma) * ramp.len / 256, ramp.len - 1)];
                try out.writeByte(ch);
            }
            try out.writeByte('\n');
        }
    }
    try out.flush();
}
