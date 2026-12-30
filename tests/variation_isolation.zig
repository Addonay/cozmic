//! Port of upstream `swash.rs` `no_coord_leakage_across_fonts`: rendering one
//! variable font must not change how the next one renders.
//!
//! Upstream reads macOS system fonts and silently passes elsewhere; this uses
//! the vendored Inter variable faces, so it runs on every host.

const std = @import("std");
const c = @import("cozmic");
const a = std.testing.allocator;

const regular_id = 1;
const italic_id = 2;

const Fixture = struct {
    raster: c.Raster,

    fn init() !Fixture {
        var raster = try c.Raster.init(a);
        errdefer raster.deinit();
        try raster.addFontSource(regular_id, "tests/fonts/InterVariable.ttf", 0);
        try raster.addFontSource(italic_id, "tests/fonts/InterVariable-Italic.ttf", 0);
        return .{ .raster = raster };
    }

    /// Pixels of 'A' at 16px, copied out of the cache. Caller owns them.
    fn render(self: *Fixture, font_id: u32, weight: u16) ![]u8 {
        const face = (try self.raster.ensureFace(font_id)) orelse return error.MissingFace;
        var cache = c.SwashCache.init(a, null);
        defer cache.deinit();
        cache.setRaster(&self.raster);
        const image = (try cache.getImage(.{
            .font_id = font_id,
            .glyph_id = @intCast(face.charIndex('A')),
            .font_size_bits = @bitCast(@as(f32, 16)),
            .x_bin = .zero,
            .y_bin = .zero,
            .font_weight = weight,
            .flags = .{},
        })) orelse return error.MissingGlyph;
        return a.dupe(u8, image.data);
    }
};

test "variation isolation: coordinates do not leak across fonts or weights" {
    var clean = try Fixture.init();
    defer clean.raster.deinit();
    const reference = try clean.render(regular_id, 400);
    defer a.free(reference);

    var used = try Fixture.init();
    defer used.raster.deinit();
    const italic = try used.render(italic_id, 700);
    defer a.free(italic);
    const after_italic = try used.render(regular_id, 400);
    defer a.free(after_italic);
    try std.testing.expectEqualSlices(u8, reference, after_italic);

    const black = try used.render(regular_id, 900);
    defer a.free(black);
    try std.testing.expect(!std.mem.eql(u8, reference, black));
    const after_black = try used.render(regular_id, 400);
    defer a.free(after_black);
    try std.testing.expectEqualSlices(u8, reference, after_black);
}
