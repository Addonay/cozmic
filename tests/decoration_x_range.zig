//! Port of upstream `tests/decoration_x_range.rs` (`#511`):
//! `DecorationSpan.xRange` covers the exact decorated glyphs in LTR and yields
//! a positive range in RTL.

const std = @import("std");
const cozmic = @import("cozmic");
const fonts = @import("common/fonts.zig");

fn underlinedBuffer(
    alloc: std.mem.Allocator,
    fs: *cozmic.FontSystem,
    family: []const u8,
    text: []const u8,
    start: usize,
    end: usize,
) !cozmic.Buffer {
    var defaults = fonts.attrsWithFamily(alloc, family);
    defer defaults.deinit();
    var underline = fonts.attrsWithFamily(alloc, family);
    defer underline.deinit();
    underline.text_decoration.underline = .single;

    var buffer = try cozmic.Buffer.initWithAllocator(alloc, cozmic.Metrics.new(14.0, 20.0));
    errdefer buffer.deinit();
    buffer.setSize(600.0, null);
    try buffer.setText(text, &defaults, .advanced, null);

    var list = try cozmic.AttrsList.init(alloc, &defaults);
    try list.add_span(start, end, &underline);
    _ = buffer.lines.items[0].setAttrsList(list);
    try buffer.shapeUntilScroll(fs, false);
    return buffer;
}

test "decoration_x_range: xRange covers the decorated glyphs" {
    const alloc = std.testing.allocator;
    var fs = try fonts.fontSystem(alloc);
    defer fs.deinit();

    var buffer = try underlinedBuffer(alloc, &fs, "Inter", "hello underline", 6, 15);
    defer buffer.deinit();

    var it = buffer.layoutRuns();
    const run = it.next() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 1), run.decorations.len);
    const span = &run.decorations[0];
    const xr = span.xRange(run.glyphs);

    var expected_min: f32 = std.math.inf(f32);
    var expected_max: f32 = -std.math.inf(f32);
    for (run.glyphs[span.glyph_range.start..span.glyph_range.end]) |g| {
        expected_min = @min(expected_min, g.x);
        expected_max = @max(expected_max, g.x + g.w);
    }

    try std.testing.expect(xr.end > xr.start);
    try std.testing.expect(xr.start > 0.0);
    try std.testing.expectEqual(expected_min, xr.start);
    try std.testing.expectEqual(expected_max, xr.end);
    try std.testing.expect(xr.end <= run.line_w + 0.01);
}

test "decoration_x_range: xRange is positive for RTL text" {
    const alloc = std.testing.allocator;
    var fs = try fonts.fontSystem(alloc);
    defer fs.deinit();

    const text = "שלום עולם";
    var buffer = try underlinedBuffer(alloc, &fs, "Noto Sans Hebrew", text, 0, text.len);
    defer buffer.deinit();

    var it = buffer.layoutRuns();
    const run = it.next() orelse return error.TestUnexpectedResult;
    try std.testing.expect(run.rtl);
    try std.testing.expectEqual(@as(usize, 1), run.decorations.len);
    const xr = run.decorations[0].xRange(run.glyphs);
    try std.testing.expect(xr.end > xr.start);
}
