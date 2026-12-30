//! Port of upstream `tests/fast_path_default_gap.rs` (`ae81b6e`):
//! a word whose prefix carries a non-default attribute span while the tail
//! falls back to default attrs must not shape the tail with the prefix's font.

const std = @import("std");
const cozmic = @import("cozmic");
const fonts = @import("common/fonts.zig");

test "fast_path_default_gap: honors default-attrs tail after styled prefix" {
    const alloc = std.testing.allocator;
    // Mirror upstream `tests/fast_path_default_gap.rs`: isolated FontSystem
    // with only Inter-Regular and FiraMono-Medium so fallback is deterministic.
    var fs = try cozmic.FontSystem.init(alloc);
    defer fs.deinit();

    const inter_bytes = try std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        "tests/fonts/Inter-Regular.ttf",
        alloc,
        .limited(1 << 24),
    );
    defer alloc.free(inter_bytes);
    const fira_bytes = try std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        "tests/fonts/FiraMono-Medium.ttf",
        alloc,
        .limited(1 << 24),
    );
    defer alloc.free(fira_bytes);
    _ = try fs.addFontBytes(inter_bytes);
    _ = try fs.addFontBytes(fira_bytes);

    var default_attrs = fonts.attrsWithFamily(alloc, "Inter");
    defer default_attrs.deinit();
    var prefix_attrs = fonts.attrsWithFamily(alloc, "Fira Mono");
    defer prefix_attrs.deinit();

    var buffer = try cozmic.Buffer.initWithAllocator(alloc, cozmic.Metrics.new(16.0, 20.0));
    defer buffer.deinit();
    var borrowed = buffer.borrowWith(&fs);
    borrowed.setSize(300.0, 100.0);
    try borrowed.setRichText(
        &.{
            .{ .text = "He", .attrs = prefix_attrs },
            .{ .text = "llo", .attrs = default_attrs },
        },
        &default_attrs,
        .advanced,
        null,
    );
    try borrowed.shapeUntilScroll(true);

    var glyph_count: usize = 0;
    var it = try borrowed.layoutRuns();
    while (it.next()) |run| {
        for (run.glyphs) |g| {
            glyph_count += 1;
            const face = fs.db.face(g.style.font_id) orelse return error.TestUnexpectedResult;
            const family = face.families[0];
            if (g.start < 2) {
                try std.testing.expect(std.mem.indexOf(u8, family, "Fira") != null);
            } else {
                try std.testing.expect(std.mem.indexOf(u8, family, "Inter") != null);
            }
        }
    }
    try std.testing.expect(glyph_count >= 5);
}
