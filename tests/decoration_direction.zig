//! Port of upstream `tests/decoration_direction.rs` (`#511`):
//! decoration spans must cover exactly the decorated glyphs when the buffer
//! has an explicit base direction (LTR or RTL), for Hebrew, Latin, and mixed
//! script boundaries, both single-line and wrapped.

const std = @import("std");
const cozmic = @import("cozmic");
const fonts = @import("common/fonts.zig");

const hebrew_prefix = "כל בני אדם נולדו ";
const hebrew_phrase = "בני חורין ושווים בערכם ובזכויותיהם";
const hebrew_text = hebrew_prefix ++ hebrew_phrase ++ ". כולם חוננו בתבונה ובמצפון, לפיכך חובה עליהם לנהוג איש ברעהו ברוח של אחוה.";

const latin_prefix = "All human beings are born ";
const latin_phrase = "free and equal in dignity and rights";
const latin_text = latin_prefix ++ latin_phrase ++ ". They are endowed with reason and conscience and should act towards one another in a spirit of brotherhood.";

const mixed_prefix = "hello there ";
const mixed_latin = "brave new ";
const mixed_hebrew = "שלום";
const mixed_text = mixed_prefix ++ mixed_latin ++ mixed_hebrew ++ " עולם goodbye";

fn underlinedBuffer(
    alloc: std.mem.Allocator,
    fs: *cozmic.FontSystem,
    family: []const u8,
    width: f32,
    direction: cozmic.Direction,
    text: []const u8,
    range_start: usize,
    range_end: usize,
) !cozmic.Buffer {
    var defaults = fonts.attrsWithFamily(alloc, family);
    defer defaults.deinit();
    var under = fonts.attrsWithFamily(alloc, family);
    defer under.deinit();
    under.text_decoration.underline = .single;

    var buffer = try cozmic.Buffer.initWithAllocator(alloc, cozmic.Metrics.new(14.0, 20.0));
    errdefer buffer.deinit();
    buffer.setSize(width, null);
    buffer.setDirection(direction);
    try buffer.setText(text, &defaults, .advanced, null);

    var list = try cozmic.AttrsList.init(alloc, &defaults);
    try list.add_span(range_start, range_end, &under);
    _ = buffer.lines.items[0].setAttrsList(list);
    try buffer.shapeUntilScroll(fs, false);
    return buffer;
}

fn checkLines(alloc: std.mem.Allocator, buffer: *const cozmic.Buffer, range_start: usize, range_end: usize) !usize {
    var decorated: usize = 0;
    var lines: usize = 0;
    var it = buffer.layoutRuns();
    while (it.next()) |run| {
        lines += 1;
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
        decorated += covered.items.len;

        for (run.decorations) |span| {
            const xr = span.xRange(run.glyphs);
            var x_min: f32 = std.math.inf(f32);
            var x_max: f32 = -std.math.inf(f32);
            for (run.glyphs[span.glyph_range.start..span.glyph_range.end]) |g| {
                x_min = @min(x_min, g.x);
                x_max = @max(x_max, g.x + g.w);
            }
            try std.testing.expectEqual(x_min, xr.start);
            try std.testing.expectEqual(x_max, xr.end);
        }
    }
    try std.testing.expect(decorated > 0);
    return lines;
}

test "decoration_direction: forced LTR and RTL across Hebrew, Latin, and mixed text" {
    const alloc = std.testing.allocator;
    var fs = try fonts.fontSystem(alloc);
    defer fs.deinit();

    const Case = struct {
        family: []const u8,
        width: f32,
        dir: cozmic.Direction,
        text: []const u8,
        start: usize,
        end: usize,
        min_lines: usize,
        exact_one: bool,
    };
    const cases = [_]Case{
        .{ .family = "Noto Sans Hebrew", .width = 2000, .dir = .right_to_left, .text = hebrew_text, .start = hebrew_prefix.len, .end = hebrew_prefix.len + hebrew_phrase.len, .min_lines = 1, .exact_one = true },
        .{ .family = "Noto Sans Hebrew", .width = 160, .dir = .right_to_left, .text = hebrew_text, .start = hebrew_prefix.len, .end = hebrew_prefix.len + hebrew_phrase.len, .min_lines = 3, .exact_one = false },
        .{ .family = "Noto Sans Hebrew", .width = 2000, .dir = .left_to_right, .text = hebrew_text, .start = hebrew_prefix.len, .end = hebrew_prefix.len + hebrew_phrase.len, .min_lines = 1, .exact_one = true },
        .{ .family = "Noto Sans Hebrew", .width = 160, .dir = .left_to_right, .text = hebrew_text, .start = hebrew_prefix.len, .end = hebrew_prefix.len + hebrew_phrase.len, .min_lines = 3, .exact_one = false },
        .{ .family = "Inter", .width = 2000, .dir = .right_to_left, .text = latin_text, .start = latin_prefix.len, .end = latin_prefix.len + latin_phrase.len, .min_lines = 1, .exact_one = true },
        .{ .family = "Inter", .width = 160, .dir = .right_to_left, .text = latin_text, .start = latin_prefix.len, .end = latin_prefix.len + latin_phrase.len, .min_lines = 3, .exact_one = false },
        .{ .family = "Inter", .width = 2000, .dir = .left_to_right, .text = latin_text, .start = latin_prefix.len, .end = latin_prefix.len + latin_phrase.len, .min_lines = 1, .exact_one = true },
        .{ .family = "Inter", .width = 160, .dir = .left_to_right, .text = latin_text, .start = latin_prefix.len, .end = latin_prefix.len + latin_phrase.len, .min_lines = 3, .exact_one = false },
        .{ .family = "Inter", .width = 2000, .dir = .left_to_right, .text = mixed_text, .start = mixed_prefix.len, .end = mixed_prefix.len + mixed_latin.len + mixed_hebrew.len, .min_lines = 1, .exact_one = true },
        .{ .family = "Inter", .width = 90, .dir = .left_to_right, .text = mixed_text, .start = mixed_prefix.len, .end = mixed_prefix.len + mixed_latin.len + mixed_hebrew.len, .min_lines = 2, .exact_one = false },
        .{ .family = "Inter", .width = 2000, .dir = .right_to_left, .text = mixed_text, .start = mixed_prefix.len, .end = mixed_prefix.len + mixed_latin.len + mixed_hebrew.len, .min_lines = 1, .exact_one = true },
        .{ .family = "Inter", .width = 90, .dir = .right_to_left, .text = mixed_text, .start = mixed_prefix.len, .end = mixed_prefix.len + mixed_latin.len + mixed_hebrew.len, .min_lines = 2, .exact_one = false },
    };

    for (cases) |tc| {
        var buffer = try underlinedBuffer(alloc, &fs, tc.family, tc.width, tc.dir, tc.text, tc.start, tc.end);
        defer buffer.deinit();
        var it = buffer.layoutRuns();
        const first = it.next() orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(tc.dir == .right_to_left, first.rtl);
        const lines = try checkLines(alloc, &buffer, tc.start, tc.end);
        if (tc.exact_one) {
            try std.testing.expectEqual(@as(usize, 1), lines);
        } else {
            try std.testing.expect(lines >= tc.min_lines);
        }
    }
}
