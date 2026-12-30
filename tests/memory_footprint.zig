//! Holds the line on what a laid out buffer costs per glyph.
const std = @import("std");
const c = @import("cozmic");
const fonts = @import("common/fonts.zig");

/// Counts bytes requested and not yet freed.
const Counting = struct {
    parent: std.mem.Allocator,
    live: usize = 0,

    fn allocator(self: *Counting) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        const ptr = self.parent.rawAlloc(len, alignment, ra) orelse return null;
        self.live += len;
        return ptr;
    }
    // Refusing to shrink in place is what glibc does in effect: the block keeps
    // its size. Lists that over-reserve and trim afterwards show up as copies.
    fn resize(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) bool {
        return false;
    }
    fn remap(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) ?[*]u8 {
        return null;
    }
    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        self.live -= memory.len;
        self.parent.rawFree(memory, alignment, ra);
    }
};

test "a laid out buffer stays near 100 bytes a glyph" {
    var fs = try fonts.fontSystem(std.testing.allocator);
    defer fs.deinit();
    var counting: Counting = .{ .parent = std.testing.allocator };
    const a = counting.allocator();
    var attrs = fonts.attrsWithFamily(std.testing.allocator, "Inter");
    defer attrs.deinit();

    {
        var buffer = try c.Buffer.initWithAllocator(a, c.Metrics.new(10, 10));
        defer buffer.deinit();
        buffer.setWrap(.word);
        buffer.setSize(80, null);
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(std.testing.allocator);
        for (0..20) |_| {
            for (0..5) |_| try text.appendSlice(std.testing.allocator, "The quick brown fox jumps over the lazy dog. ");
            try text.append(std.testing.allocator, '\n');
        }
        try buffer.setText(text.items, &attrs, .advanced, null);
        try buffer.shapeUntilScroll(&fs, false);
        var glyphs: usize = 0;
        var runs = buffer.layoutRuns();
        while (runs.next()) |run| glyphs += run.glyphs.len;
        try std.testing.expect(glyphs > 1000);
        // 0.4.0 held about 235 for prose.
        try std.testing.expect(counting.live / glyphs < 130);
    }
    try std.testing.expectEqual(@as(usize, 0), counting.live);
}

test "stored glyphs stay small" {
    try std.testing.expect(@sizeOf(c.LayoutGlyph) <= 40);
    try std.testing.expect(@sizeOf(c.shape.LineGlyph) <= 32);
}

test "glyph styles survive until the last line that uses them" {
    const a = std.testing.allocator;
    const styles = try c.layout.GlyphStyles.create(a, 2);
    styles.items()[0] = .{ .font_size = 12 };
    styles.items()[1] = .{ .font_size = 20 };
    var first = c.LayoutLine.init(a);
    first.styles = styles;
    var second = c.LayoutLine.init(a);
    second.styles = styles.retain();
    first.deinit();
    try std.testing.expectEqual(@as(f32, 20), second.styles.?.items()[1].font_size);
    second.deinit();
}
