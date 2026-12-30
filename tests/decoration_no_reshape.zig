//! Port of upstream `tests/decoration_no_reshape.rs` (`#511`):
//! a decoration-only change must not reshape the line, while a shaping-relevant
//! change (font size) still does.

const std = @import("std");
const cozmic = @import("cozmic");
const fonts = @import("common/fonts.zig");

const GlyphIdentity = struct {
    font_id: cozmic.FontId,
    glyph_id: u16,
    w: f32,
};

fn collectGlyphs(alloc: std.mem.Allocator, buffer: *const cozmic.Buffer) ![]GlyphIdentity {
    var out: std.ArrayList(GlyphIdentity) = .empty;
    errdefer out.deinit(alloc);
    var it = buffer.layoutRuns();
    while (it.next()) |run| {
        for (run.glyphs) |g| {
            try out.append(alloc, .{
                .font_id = g.style.font_id,
                .glyph_id = g.glyph_id,
                .w = g.w,
            });
        }
    }
    return out.toOwnedSlice(alloc);
}

fn shapedBuffer(alloc: std.mem.Allocator, fs: *cozmic.FontSystem) !cozmic.Buffer {
    var defaults = fonts.attrsWithFamily(alloc, "Inter");
    defer defaults.deinit();
    var buffer = try cozmic.Buffer.initWithAllocator(alloc, cozmic.Metrics.new(14.0, 20.0));
    errdefer buffer.deinit();
    buffer.setSize(400.0, null);
    try buffer.setText("hello underlined world", &defaults, .advanced, null);
    try buffer.shapeUntilScroll(fs, false);
    return buffer;
}

test "decoration_no_reshape: decoration-only change does not reshape" {
    const alloc = std.testing.allocator;
    var fs = try fonts.fontSystem(alloc);
    defer fs.deinit();

    var buffer = try shapedBuffer(alloc, &fs);
    defer buffer.deinit();
    const before = try collectGlyphs(alloc, &buffer);
    defer alloc.free(before);
    try std.testing.expect(before.len > 0);

    var defaults = fonts.attrsWithFamily(alloc, "Inter");
    defer defaults.deinit();
    var under = fonts.attrsWithFamily(alloc, "Inter");
    defer under.deinit();
    under.text_decoration.underline = .single;

    var list = try cozmic.AttrsList.init(alloc, &defaults);
    try list.add_span(6, 16, &under);

    const reshaped = buffer.lines.items[0].setAttrsList(list);
    try std.testing.expect(!reshaped);

    try buffer.shapeUntilScroll(&fs, false);
    const after = try collectGlyphs(alloc, &buffer);
    defer alloc.free(after);
    try std.testing.expectEqualSlices(GlyphIdentity, before, after);

    var has_decoration = false;
    var it = buffer.layoutRuns();
    while (it.next()) |run| {
        if (run.decorations.len > 0) has_decoration = true;
    }
    try std.testing.expect(has_decoration);
}

test "decoration_no_reshape: font size change reshapes" {
    const alloc = std.testing.allocator;
    var fs = try fonts.fontSystem(alloc);
    defer fs.deinit();

    var buffer = try shapedBuffer(alloc, &fs);
    defer buffer.deinit();

    var defaults = fonts.attrsWithFamily(alloc, "Inter");
    defer defaults.deinit();
    var big = fonts.attrsWithFamily(alloc, "Inter");
    defer big.deinit();
    big.metrics_opt = cozmic.attrs.CacheMetrics.from_metrics(cozmic.Metrics.new(24.0, 30.0));

    var list = try cozmic.AttrsList.init(alloc, &defaults);
    try list.add_span(0, 5, &big);

    const reshaped = buffer.lines.items[0].setAttrsList(list);
    try std.testing.expect(reshaped);
}
