//! Basic text shaping, wrapping, and measurement with `cozmic`.
//!
//! Run with: `zig build run`

const std = @import("std");
const cozmic = @import("cozmic");

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;

    var out_buf: [4096]u8 = undefined;
    var out_file: std.Io.File.Writer = .initStreaming(.stdout(), io, &out_buf);
    const out = &out_file.interface;

    var fs = try cozmic.FontSystem.init(allocator);
    defer fs.deinit();

    const stats = fs.loadSystemFonts(io);
    try out.print("loaded {d} system font faces ({d} file errors)\n", .{
        stats.faces_added,
        stats.file_errors,
    });
    if (!fs.hasShaper()) {
        try out.print("no HarfBuzz backend available; nothing to shape\n", .{});
        try out.flush();
        return;
    }

    var attrs = cozmic.Attrs.init(allocator);
    defer attrs.deinit();
    attrs.family = .sans_serif;
    attrs.color_opt = cozmic.Color.rgb(0x1E, 0x1E, 0x2E);

    const metrics = cozmic.Metrics.new(16.0, 22.0);
    var buffer = try cozmic.Buffer.initEmpty(allocator, metrics);
    defer buffer.deinit();

    buffer.setSize(320.0, null);
    buffer.setWrap(.word);
    try buffer.setText(
        "The quick brown fox jumps over the lazy dog. Cozmic shapes, wraps, and lays out Unicode text in Zig.",
        &attrs,
        .advanced,
        null,
    );
    try buffer.shapeUntilScroll(&fs, false);

    const measured = buffer.measure();
    try out.print("metrics: {f}, measured box: {d:.1} x {d:.1} px\n", .{
        metrics,
        measured.width,
        measured.height,
    });

    var runs: usize = 0;
    var total_glyphs: usize = 0;
    var missing: usize = 0;
    var it = buffer.layoutRuns();
    while (it.next()) |run| {
        runs += 1;
        total_glyphs += run.glyphs.len;
        for (run.glyphs) |g| {
            if (g.glyph_id == 0) missing += 1;
        }
        try out.print("  run {d}: y={d:.1} width={d:.1}px glyphs={d} rtl={}\n", .{
            runs,
            run.line_y,
            run.line_w,
            run.glyphs.len,
            run.rtl,
        });
    }

    try out.print("total: {d} visual line(s), {d} glyphs, {d} missing\n", .{
        runs,
        total_glyphs,
        missing,
    });
    try out.flush();
}
