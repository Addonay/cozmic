//! Port of upstream `tests/decoration_wrap.rs` (`da8115a`, `#511`):
//! decoration spans follow text across wrapped visual lines and must not
//! bridge undecorated gaps between separate identically styled spans.

const std = @import("std");
const cozmic = @import("cozmic");
const fonts = @import("common/fonts.zig");

test "decoration_wrap: wrapped underline covers every line it touches" {
    const alloc = std.testing.allocator;
    var fs = try fonts.fontSystem(alloc);
    defer fs.deinit();

    var defaults = fonts.attrsWithFamily(alloc, "Inter");
    defer defaults.deinit();
    var under = fonts.attrsWithFamily(alloc, "Inter");
    defer under.deinit();
    under.text_decoration.underline = .single;

    var buffer = try cozmic.Buffer.initWithAllocator(alloc, cozmic.Metrics.new(14.0, 20.0));
    defer buffer.deinit();
    buffer.setSize(120.0, null);

    const text = "alpha beta gamma delta epsilon zeta eta theta iota kappa";
    try buffer.setText(text, &defaults, .advanced, null);

    const range_start: usize = 6;
    const range_end: usize = 47;
    var list = try cozmic.AttrsList.init(alloc, &defaults);
    try list.add_span(range_start, range_end, &under);
    _ = buffer.lines.items[0].setAttrsList(list);
    try buffer.shapeUntilScroll(&fs, false);

    var line_count: usize = 0;
    var it = buffer.layoutRuns();
    while (it.next()) |run| {
        line_count += 1;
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
    }
    try std.testing.expect(line_count >= 3);
}

test "decoration_wrap: separate spans do not bridge the gap between them" {
    const alloc = std.testing.allocator;
    var fs = try fonts.fontSystem(alloc);
    defer fs.deinit();

    var defaults = fonts.attrsWithFamily(alloc, "Inter");
    defer defaults.deinit();
    var under = fonts.attrsWithFamily(alloc, "Inter");
    defer under.deinit();
    under.text_decoration.underline = .single;

    var buffer = try cozmic.Buffer.initWithAllocator(alloc, cozmic.Metrics.new(14.0, 20.0));
    defer buffer.deinit();
    buffer.setSize(600.0, null);

    const text = "underlined plain underlined";
    try buffer.setText(text, &defaults, .advanced, null);

    var list = try cozmic.AttrsList.init(alloc, &defaults);
    try list.add_span(0, 10, &under);
    try list.add_span(17, 27, &under);
    _ = buffer.lines.items[0].setAttrsList(list);
    try buffer.shapeUntilScroll(&fs, false);

    var it = buffer.layoutRuns();
    const run = it.next() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 2), run.decorations.len);

    var count: usize = 0;
    for (run.decorations) |span| {
        for (run.glyphs[span.glyph_range.start..span.glyph_range.end]) |g| {
            const in_first = g.start < 10;
            const in_second = g.start >= 17 and g.start < 27;
            try std.testing.expect(in_first or in_second);
            count += 1;
        }
    }
    try std.testing.expect(count > 0);
}
