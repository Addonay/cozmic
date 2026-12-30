//! Port of upstream `tests/decoration_rtl.rs` (`#511`):
//! decoration spans on RTL text must cover exactly the decorated glyphs with
//! matching x extents on single, rich-text right-aligned, and wrapped lines.

const std = @import("std");
const cozmic = @import("cozmic");
const fonts = @import("common/fonts.zig");

fn rtlBuffer(
    alloc: std.mem.Allocator,
    fs: *cozmic.FontSystem,
    width: f32,
    text: []const u8,
    range_start: usize,
    range_end: usize,
) !cozmic.Buffer {
    var defaults = fonts.attrsWithFamily(alloc, "Noto Sans Hebrew");
    defer defaults.deinit();
    var under = fonts.attrsWithFamily(alloc, "Noto Sans Hebrew");
    defer under.deinit();
    under.text_decoration.underline = .single;

    var buffer = try cozmic.Buffer.initWithAllocator(alloc, cozmic.Metrics.new(14.0, 20.0));
    errdefer buffer.deinit();
    buffer.setSize(width, null);
    try buffer.setText(text, &defaults, .advanced, null);

    var list = try cozmic.AttrsList.init(alloc, &defaults);
    try list.add_span(range_start, range_end, &under);
    _ = buffer.lines.items[0].setAttrsList(list);
    try buffer.shapeUntilScroll(fs, false);
    return buffer;
}

fn checkLines(alloc: std.mem.Allocator, buffer: *const cozmic.Buffer, range_start: usize, range_end: usize) !void {
    var it = buffer.layoutRuns();
    while (it.next()) |run| {
        var covered: std.ArrayList(usize) = .empty;
        defer covered.deinit(alloc);
        for (run.decorations) |span| {
            for (run.glyphs[span.glyph_range.start..span.glyph_range.end]) |g| {
                try covered.append(alloc, g.start);
            }
        }
        std.mem.sort(usize, covered.items, {}, std.sort.asc(usize));

        var expected: std.ArrayList(usize) = .empty;
        defer expected.deinit(alloc);
        for (run.glyphs) |g| {
            if (g.start >= range_start and g.start < range_end) {
                try expected.append(alloc, g.start);
            }
        }
        std.mem.sort(usize, expected.items, {}, std.sort.asc(usize));
        try std.testing.expectEqualSlices(usize, expected.items, covered.items);

        for (run.decorations) |span| {
            const xr = span.xRange(run.glyphs);
            var x_min: f32 = std.math.inf(f32);
            var x_max: f32 = -std.math.inf(f32);
            for (run.glyphs[span.glyph_range.start..span.glyph_range.end]) |g| {
                try std.testing.expect(g.start >= range_start and g.start < range_end);
                x_min = @min(x_min, g.x);
                x_max = @max(x_max, g.x + g.w);
            }
            try std.testing.expectEqual(x_min, xr.start);
            try std.testing.expectEqual(x_max, xr.end);
        }
    }
}

test "decoration_rtl: single line underline extent matches its glyphs" {
    const alloc = std.testing.allocator;
    const prefix = "כל אדם יש לו הזכות ";
    const phrase = "לחיים, לחרות ולבטחון אישי";
    const text = prefix ++ phrase ++ ".";
    const range_start = prefix.len;
    const range_end = prefix.len + phrase.len;

    var fs = try fonts.fontSystem(alloc);
    defer fs.deinit();
    var buffer = try rtlBuffer(alloc, &fs, 600.0, text, range_start, range_end);
    defer buffer.deinit();

    var count: usize = 0;
    var first_rtl = false;
    var it = buffer.layoutRuns();
    while (it.next()) |run| {
        if (count == 0) first_rtl = run.rtl;
        count += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), count);
    try std.testing.expect(first_rtl);
    try checkLines(alloc, &buffer, range_start, range_end);
}

test "decoration_rtl: right-aligned metadata spans match their glyphs" {
    const alloc = std.testing.allocator;
    const a_txt = "כל בני אדם נולדו ";
    const b_txt = "בני חורין ושווים בערכם ובזכויותיהם";
    const c_txt = ". כולם חוננו ";
    const d_txt = "בתבונה ובמצפון";
    const e_txt = ", לפיכך חובה עליהם לנהוג איש ברעהו ברוח של אחוה.";
    const text = a_txt ++ b_txt ++ c_txt ++ d_txt ++ e_txt;
    const range_start = a_txt.len;
    const range_end = a_txt.len + b_txt.len;

    var fs = try fonts.fontSystem(alloc);
    defer fs.deinit();
    var defaults = fonts.attrsWithFamily(alloc, "Noto Sans Hebrew");
    defer defaults.deinit();

    var buffer = try cozmic.Buffer.initWithAllocator(alloc, cozmic.Metrics.new(16.0, 26.0));
    defer buffer.deinit();
    buffer.setSize(880.0, null);
    try buffer.setText(text, &defaults, .advanced, null);

    var list = try cozmic.AttrsList.init(alloc, &defaults);
    var plain = fonts.attrsWithFamily(alloc, "Noto Sans Hebrew");
    defer plain.deinit();
    plain.metadata = 0;
    try list.add_span(0, a_txt.len, &plain);

    var underlined = fonts.attrsWithFamily(alloc, "Noto Sans Hebrew");
    defer underlined.deinit();
    underlined.text_decoration.underline = .single;
    underlined.metadata = 1;
    underlined.color_opt = cozmic.Color.rgb(0x40, 0xC0, 0x40);
    try list.add_span(range_start, range_end, &underlined);

    var mid = fonts.attrsWithFamily(alloc, "Noto Sans Hebrew");
    defer mid.deinit();
    mid.metadata = 2;
    try list.add_span(range_end, range_end + c_txt.len, &mid);

    var bold = fonts.attrsWithFamily(alloc, "Noto Sans Hebrew");
    defer bold.deinit();
    bold.metadata = 3;
    bold.weight = cozmic.Weight.bold;
    try list.add_span(range_end + c_txt.len, range_end + c_txt.len + d_txt.len, &bold);

    var tail = fonts.attrsWithFamily(alloc, "Noto Sans Hebrew");
    defer tail.deinit();
    tail.metadata = 4;
    try list.add_span(range_end + c_txt.len + d_txt.len, text.len, &tail);

    _ = buffer.lines.items[0].setAttrsList(list);
    _ = buffer.lines.items[0].setAlign(.right);
    try buffer.shapeUntilScroll(&fs, false);

    try checkLines(alloc, &buffer, range_start, range_end);
    var it = buffer.layoutRuns();
    while (it.next()) |run| {
        for (run.decorations) |span| {
            try std.testing.expectEqual(@as(usize, 1), run.glyphs[span.glyph_range.start].style.metadata);
        }
    }
}

test "decoration_rtl: wrapped underline covers every line it touches" {
    const alloc = std.testing.allocator;
    const prefix = "כל בני אדם נולדו ";
    const phrase = "בני חורין ושווים בערכם ובזכויותיהם";
    const text = prefix ++ phrase ++ ". כולם חוננו בתבונה ובמצפון, לפיכך חובה עליהם לנהוג איש ברעהו ברוח של אחוה.";
    const range_start = prefix.len;
    const range_end = prefix.len + phrase.len;

    var fs = try fonts.fontSystem(alloc);
    defer fs.deinit();
    var buffer = try rtlBuffer(alloc, &fs, 160.0, text, range_start, range_end);
    defer buffer.deinit();

    var lines: usize = 0;
    var it = buffer.layoutRuns();
    while (it.next()) |_| lines += 1;
    try std.testing.expect(lines >= 3);
    try checkLines(alloc, &buffer, range_start, range_end);
}
